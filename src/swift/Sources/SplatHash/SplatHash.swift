// SplatHash — Swift implementation
//
// Encodes any image into 16 bytes and reconstructs a 32×32 preview.
// An image is decomposed into a background color (Mean) and six Gaussian blobs (Splats):
//   - 3 Baryons: full-color Splats for dominant color features
//   - 3 Leptons: luma-only Splats for texture and detail
//
// Splat positions are found by separable 2-D Gaussian correlation (matching pursuit).
// Ridge Regression then refines the color weights of all Splats simultaneously to
// minimise reconstruction error.  All computation is done in Oklab for perceptual
// uniformity.  The final hash fits into exactly 128 bits.
//
// Must produce bit-identical output to the Go reference implementation.

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

// MARK: - Constants

public let targetSize = 32
private let ridgeLambda = 0.001
private let sigmaValues: [Double] = [0.025, 0.1, 0.2, 0.35]
private let gaussTableMax = 1923 // max dsq = 31² + 31² = 1922 for a 32×32 grid

// MARK: - Types

public struct Splat: Sendable {
    public var x: Double
    public var y: Double
    public var sigma: Double
    public var l: Double
    public var a: Double
    public var b: Double
    public var isLepton: Bool
}

public enum SplatHashError: Error, Sendable {
    case invalidHash
}

// MARK: - Precomputed LUTs

private struct Tables: Sendable {
    let gaussLUT: [[Double]]
    let gaussKernel1D: [[Double]]
    let kernelHW: [Int]
    let gaussPow: [Double]
    let srgbLinLUT: [Double]
    let linToSrgbLUT: [Double]
    let cbrtLUT: [Double]
}

private let tables: Tables = {
    let W = 32
    let W2 = W * W

    var gaussLUT = [[Double]](repeating: [Double](repeating: 0, count: gaussTableMax), count: 4)
    var gaussKernel1D = [[Double]]()
    var kernelHW = [Int](repeating: 0, count: 4)
    var gaussPow = [Double](repeating: 0, count: 4)

    for si in 0 ..< 4 {
        let sigma = sigmaValues[si]
        let scale2 = 2.0 * sigma * sigma * Double(W2)
        for dsq in 0 ..< gaussTableMax {
            var v = exp(-Double(dsq) / scale2)
            if v < 1e-7 { v = 0 }
            gaussLUT[si][dsq] = v
        }
        // Build 1-D half-kernel.
        var hw = 0
        for d in 0 ..< W {
            if gaussLUT[si][d * d] < 1e-7 { break }
            hw = d
        }
        kernelHW[si] = hw
        var kern = [Double](repeating: 0, count: hw + 1)
        for d in 0 ... hw {
            kern[d] = gaussLUT[si][d * d]
        }
        gaussKernel1D.append(kern)
        // Normalization factor gg = (Σ_d k[d]²)²
        var sum1D = 0.0
        for d in -hw ... hw {
            let v = kern[abs(d)]
            sum1D += v * v
        }
        gaussPow[si] = sum1D * sum1D
    }

    // sRGB → linear LUT (8-bit input, full-range).
    var srgbLinLUT = [Double](repeating: 0, count: 256)
    for v in 0 ..< 256 {
        let c = Double(v) / 255.0
        if c <= 0.04045 {
            srgbLinLUT[v] = c / 12.92
        } else {
            srgbLinLUT[v] = pow((c + 0.055) / 1.055, 2.4)
        }
    }

    // linear → sRGB gamma LUT (1024 steps over [0, 1]).
    var linToSrgbLUT = [Double](repeating: 0, count: 1024)
    for i in 0 ..< 1024 {
        let c = Double(i) / 1023.0
        linToSrgbLUT[i] = _linToSrgbScalar(c)
    }

    // Cube-root LUT for [0, 1].
    var cbrtLUT = [Double](repeating: 0, count: 1025)
    for i in 0 ... 1024 {
        cbrtLUT[i] = cbrt(Double(i) / 1024.0)
    }

    return Tables(
        gaussLUT: gaussLUT,
        gaussKernel1D: gaussKernel1D,
        kernelHW: kernelHW,
        gaussPow: gaussPow,
        srgbLinLUT: srgbLinLUT,
        linToSrgbLUT: linToSrgbLUT,
        cbrtLUT: cbrtLUT,
    )
}()

// MARK: - Small math helpers

private func _linToSrgbScalar(_ c: Double) -> Double {
    if c <= 0.0031308 {
        return 12.92 * c
    }
    if c < 0 {
        return 0
    }
    return 1.055 * pow(c, 1.0 / 2.4) - 0.055
}

private func cbrtFast(_ x: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return tables.cbrtLUT[1024] }
    return tables.cbrtLUT[Int(x * 1024.0 + 0.5)]
}

private func linToSrgbFast(_ c: Double) -> Double {
    if c <= 0 { return 0 }
    if c >= 1 { return 1 }
    return tables.linToSrgbLUT[Int(c * 1023.0 + 0.5)]
}

private func sigmaIndex(_ sigma: Double) -> Int {
    var si = 0
    var minD = abs(sigmaValues[0] - sigma)
    for i in 1 ..< 4 {
        let d = abs(sigmaValues[i] - sigma)
        if d < minD {
            minD = d
            si = i
        }
    }
    return si
}

@inline(__always)
private func clampi(_ v: Int, lo: Int, hi: Int) -> Int {
    if v < lo { return lo }
    if v > hi { return hi }
    return v
}

// MARK: - Public API

/// Encode raw RGBA pixels into a 16-byte SplatHash.
///
/// - Parameters:
///   - rgba: Raw RGBA pixel data (4 bytes per pixel, row-major).
///   - width: Source image width in pixels.
///   - height: Source image height in pixels.
/// - Returns: Exactly 16 bytes.
public func encode(rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
    let W = targetSize
    let H = targetSize

    // 1. Preprocess → Oklab 32×32 grid (point-sampled, LUT-accelerated).
    let grid = imageToOklabGrid(rgba: rgba, srcW: width, srcH: height, w: W, h: H)

    // 2. Compute mean and quantise immediately so the solver optimises against
    // the reconstructed mean rather than the perfect floating-point mean.
    let mean = computeMean(grid)
    let packedMean = packMean(l: mean.0, a: mean.1, b: mean.2)
    let (meanL, meanA, meanB) = unpackMean(packedMean)

    // 3. Initial residuals (flat per-pixel slices, not interleaved).
    let N = W * H
    var resL = [Double](repeating: 0, count: N)
    var resA = [Double](repeating: 0, count: N)
    var resB = [Double](repeating: 0, count: N)
    for i in 0 ..< N {
        let idx = i * 3
        resL[i] = grid[idx] - meanL
        resA[i] = grid[idx + 1] - meanA
        resB[i] = grid[idx + 2] - meanB
    }

    // 4. Greedy matching pursuit using separable Gaussian correlation.
    var basis = findAllSplats(&resL, &resA, &resB, w: W, h: H, nSplats: 6)

    // 5. Global Ridge Regression over all splat weights simultaneously.
    if !basis.isEmpty {
        basis = solveV4Weights(basis, grid: grid, meanL: meanL, meanA: meanA, meanB: meanB, w: W, h: H)
    }

    // 6. Bit-pack into 16 bytes.
    return packV4(mean: packedMean, splats: basis)
}

/// Decode a 16-byte SplatHash into a 32×32 RGBA image.
///
/// - Parameter hash: Exactly 16 bytes.
/// - Returns: 32×32×4 = 4096 bytes of RGBA pixel data.
/// - Throws: `SplatHashError.invalidHash` if the input is not exactly 16 bytes.
public func decode(_ hash: [UInt8]) throws(SplatHashError) -> [UInt8] {
    guard hash.count == 16 else {
        throw .invalidHash
    }

    let (meanL, meanA, meanB, splats) = unpackV4(hash)
    let w = 32, h = 32
    var grid = [Double](repeating: 0, count: w * h * 3)

    // Fill with background colour.
    for i in 0 ..< (w * h) {
        grid[i * 3] = meanL
        grid[i * 3 + 1] = meanA
        grid[i * 3 + 2] = meanB
    }

    // Composite splats.
    for s in splats {
        addSplatToGrid(&grid, s: s, w: w, h: h)
    }

    // Convert to RGBA bytes.
    var out = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0 ..< h {
        for x in 0 ..< w {
            let idx = (y * w + x) * 3
            let (r, g, b) = oklabToSrgb(l: grid[idx], a: grid[idx + 1], b: grid[idx + 2])
            let p = (y * w + x) * 4
            out[p] = UInt8(clampi(Int(r * 255 + 0.5), lo: 0, hi: 255))
            out[p + 1] = UInt8(clampi(Int(g * 255 + 0.5), lo: 0, hi: 255))
            out[p + 2] = UInt8(clampi(Int(b * 255 + 0.5), lo: 0, hi: 255))
            out[p + 3] = 255
        }
    }
    return out
}

// MARK: - Solver math

private func solveV4Weights(_ basis: [Splat], grid: [Double],
                            meanL: Double, meanA: Double, meanB: Double,
                            w: Int, h: Int) -> [Splat]
{
    let nTotal = basis.count
    let M = w * h

    // Reconstruct full target vectors (grid − mean) from the original grid.
    var tL = [Double](repeating: 0, count: M)
    var tA = [Double](repeating: 0, count: M)
    var tB = [Double](repeating: 0, count: M)
    for i in 0 ..< M {
        let idx = i * 3
        tL[i] = grid[idx] - meanL
        tA[i] = grid[idx + 1] - meanA
        tB[i] = grid[idx + 2] - meanB
    }

    // Precompute activation maps.
    var activations = [[Double]]()
    activations.reserveCapacity(nTotal)
    for i in 0 ..< nTotal {
        activations.append(computeBasisMap(basis[i], w: w, h: h))
    }

    // Solve L for all 6 splats (Baryons + Leptons both contribute luminance).
    // Solve A and B for Baryons only (first up-to-3); Leptons are luma-only.
    let nBaryons = min(nTotal, 3)
    let xL = solveChannel(activations, target: tL, n: nTotal, lambda: ridgeLambda)
    let xA = solveChannel(Array(activations[..<nBaryons]), target: tA, n: nBaryons, lambda: ridgeLambda)
    let xB = solveChannel(Array(activations[..<nBaryons]), target: tB, n: nBaryons, lambda: ridgeLambda)

    var out = [Splat]()
    out.reserveCapacity(nTotal)
    for i in 0 ..< nTotal {
        var s = basis[i]
        s.l = xL[i]
        if i < 3 {
            s.a = xA[i]
            s.b = xB[i]
        } else {
            s.a = 0
            s.b = 0
        }
        out.append(s)
    }
    return out
}

private func solveChannel(_ activations: [[Double]], target: [Double],
                          n: Int, lambda: Double) -> [Double]
{
    if n == 0 { return [] }
    let M = target.count
    var ATA = [Double](repeating: 0, count: n * n)
    var ATb = [Double](repeating: 0, count: n)
    for i in 0 ..< n {
        let rowI = activations[i]
        for j in i ..< n {
            var sum = 0.0
            let rowJ = activations[j]
            for p in 0 ..< M {
                sum += rowI[p] * rowJ[p]
            }
            ATA[i * n + j] = sum
            ATA[j * n + i] = sum
        }
        var sumB = 0.0
        for p in 0 ..< M {
            sumB += rowI[p] * target[p]
        }
        ATb[i] = sumB
    }
    for i in 0 ..< n {
        ATA[i * n + i] += lambda
    }
    return solveLinearSystem(&ATA, &ATb, n: n)
}

private func computeBasisMap(_ s: Splat, w: Int, h: Int) -> [Double] {
    var out = [Double](repeating: 0, count: w * h)
    let si = sigmaIndex(s.sigma)
    let hw = tables.kernelHW[si]
    let cx = Int(s.x * Double(w))
    let cy = Int(s.y * Double(h))
    let y0 = clampi(cy - hw, lo: 0, hi: h - 1)
    let y1 = clampi(cy + hw, lo: 0, hi: h - 1)
    let x0 = clampi(cx - hw, lo: 0, hi: w - 1)
    let x1 = clampi(cx + hw, lo: 0, hi: w - 1)
    for y in y0 ... y1 {
        let dy = y - cy
        let rowBase = y * w
        for x in x0 ... x1 {
            let dx = x - cx
            let dsq = dx * dx + dy * dy
            if dsq < gaussTableMax {
                out[rowBase + x] = tables.gaussLUT[si][dsq]
            }
        }
    }
    return out
}

private func solveLinearSystem(_ A: inout [Double], _ b: inout [Double], n: Int) -> [Double] {
    for k in 0 ..< (n - 1) {
        for i in (k + 1) ..< n {
            let factor = A[i * n + k] / A[k * n + k]
            for j in k ..< n {
                A[i * n + j] -= factor * A[k * n + j]
            }
            b[i] -= factor * b[k]
        }
    }
    var x = [Double](repeating: 0, count: n)
    for i in stride(from: n - 1, through: 0, by: -1) {
        var sum = 0.0
        for j in (i + 1) ..< n {
            sum += A[i * n + j] * x[j]
        }
        x[i] = (b[i] - sum) / A[i * n + i]
    }
    return x
}

// MARK: - Greedy search: sequential matching pursuit

private func findAllSplats(_ resL: inout [Double], _ resA: inout [Double],
                           _ resB: inout [Double], w: Int, h: Int,
                           nSplats: Int) -> [Splat]
{
    var splats = [Splat]()
    let N = w * h

    // Pre-allocate scratch buffers.
    var tmpL = [Double](repeating: 0, count: N)
    var tmpA = [Double](repeating: 0, count: N)
    var tmpB = [Double](repeating: 0, count: N)
    var scoreMap = [Double](repeating: -1, count: N)
    var sigmaMap = [Int8](repeating: -1, count: N)

    while splats.count < nSplats {
        let isBaryon = splats.count < 3

        // 1. Build per-pixel score map over all 4 sigmas.
        for i in 0 ..< N {
            scoreMap[i] = -1
            sigmaMap[i] = -1
        }

        for si in 0 ..< 4 {
            let kern = tables.gaussKernel1D[si]
            let hw = tables.kernelHW[si]
            let invGG = 1.0 / tables.gaussPow[si]

            // Horizontal pass (zero-padding).
            for y in 0 ..< h {
                let rowOff = y * w
                for x in 0 ..< w {
                    var sL = kern[0] * resL[rowOff + x]
                    var sA = kern[0] * resA[rowOff + x]
                    var sB = kern[0] * resB[rowOff + x]
                    for d in 1 ... hw {
                        let k = kern[d]
                        let xl = x - d
                        if xl >= 0 {
                            sL += k * resL[rowOff + xl]
                            if isBaryon {
                                sA += k * resA[rowOff + xl]
                                sB += k * resB[rowOff + xl]
                            }
                        }
                        let xr = x + d
                        if xr < w {
                            sL += k * resL[rowOff + xr]
                            if isBaryon {
                                sA += k * resA[rowOff + xr]
                                sB += k * resB[rowOff + xr]
                            }
                        }
                    }
                    tmpL[rowOff + x] = sL
                    if isBaryon {
                        tmpA[rowOff + x] = sA
                        tmpB[rowOff + x] = sB
                    }
                }
            }

            // Vertical pass (zero-padding) + score update.
            for x in 0 ..< w {
                for y in 0 ..< h {
                    var sL = kern[0] * tmpL[y * w + x]
                    var sA = kern[0] * tmpA[y * w + x]
                    var sB = kern[0] * tmpB[y * w + x]
                    for d in 1 ... hw {
                        let k = kern[d]
                        let yu = y - d
                        if yu >= 0 {
                            sL += k * tmpL[yu * w + x]
                            if isBaryon {
                                sA += k * tmpA[yu * w + x]
                                sB += k * tmpB[yu * w + x]
                            }
                        }
                        let yd = y + d
                        if yd < h {
                            sL += k * tmpL[yd * w + x]
                            if isBaryon {
                                sA += k * tmpA[yd * w + x]
                                sB += k * tmpB[yd * w + x]
                            }
                        }
                    }
                    let i = y * w + x
                    let score: Double = if isBaryon {
                        (sL * sL + sA * sA + sB * sB) * invGG
                    } else {
                        sL * sL * invGG
                    }
                    if score > scoreMap[i] {
                        scoreMap[i] = score
                        sigmaMap[i] = Int8(si)
                    }
                }
            }
        }

        // 2. Find single best pixel.
        var bestScore = -1.0
        var bestIdx = -1
        for i in 0 ..< N {
            if scoreMap[i] > bestScore {
                bestScore = scoreMap[i]
                bestIdx = i
            }
        }
        if bestIdx < 0 || bestScore < 1e-9 {
            break
        }

        let bx = bestIdx % w
        let by = bestIdx / w
        let si = Int(sigmaMap[bestIdx])
        let kern = tables.gaussKernel1D[si]
        let hw = tables.kernelHW[si]
        let gg = tables.gaussPow[si]

        // 3. Compute L, A, B dot-products at winner (zero-padding).
        var dotL = 0.0, dotA = 0.0, dotB = 0.0
        for dy in -hw ... hw {
            let yy = by + dy
            if yy < 0 || yy >= h { continue }
            let ky = kern[abs(dy)]
            for dx in -hw ... hw {
                let xx = bx + dx
                if xx < 0 || xx >= w { continue }
                let kv = ky * kern[abs(dx)]
                let off = yy * w + xx
                dotL += kv * resL[off]
                dotA += kv * resA[off]
                dotB += kv * resB[off]
            }
        }
        let invGG = 1.0 / gg
        let splat = Splat(
            x: Double(bx) / Double(w),
            y: Double(by) / Double(h),
            sigma: sigmaValues[si],
            l: dotL * invGG,
            a: dotA * invGG,
            b: dotB * invGG,
            isLepton: !isBaryon,
        )
        splats.append(splat)

        // 4. Subtract splat footprint from residuals.
        let y0 = clampi(by - hw, lo: 0, hi: h - 1)
        let y1 = clampi(by + hw, lo: 0, hi: h - 1)
        let x0 = clampi(bx - hw, lo: 0, hi: w - 1)
        let x1 = clampi(bx + hw, lo: 0, hi: w - 1)
        for y in y0 ... y1 {
            let dy = y - by
            let rowBase = y * w
            for x in x0 ... x1 {
                let dx = x - bx
                let dsq = dx * dx + dy * dy
                if dsq >= gaussTableMax { continue }
                let wVal = tables.gaussLUT[si][dsq]
                if wVal == 0 { continue }
                let off = rowBase + x
                resL[off] -= splat.l * wVal
                resA[off] -= splat.a * wVal
                resB[off] -= splat.b * wVal
            }
        }
    }
    return splats
}

// MARK: - Bit packing

/// packV4 encodes the hash into 128 bits:
///   Mean      : 16 bits  (6L + 5A + 5B)
///   3 Baryons : 22 bits each = 66 bits  (x4 y4 σ2 L4 A4 B4 — full colour)
///   3 Leptons : 15 bits each = 45 bits  (x4 y4 σ2 L5      — luma-only)
///   Reserved  :  1 bit
///   Total     : 128 bits
private func packV4(mean: UInt16, splats: [Splat]) -> [UInt8] {
    var bw = BitWriter()
    bw.write(UInt64(mean), bits: 16)

    // 3 Baryon splats (full-colour) — 22 bits each: x4 y4 σ2 L4 A4 B4.
    var count = 0
    for s in splats {
        if s.isLepton { continue }
        if count >= 3 { break }
        let xi = clampi(Int(s.x * 15.0 + 0.5), lo: 0, hi: 15)
        let yi = clampi(Int(s.y * 15.0 + 0.5), lo: 0, hi: 15)
        let sigI = sigmaIndex(s.sigma)
        let lQ = quant(s.l, lo: -0.8, hi: 0.8, bits: 4)
        let aQ = quant(s.a, lo: -0.4, hi: 0.4, bits: 4)
        let bQ = quant(s.b, lo: -0.4, hi: 0.4, bits: 4)
        bw.write(UInt64(xi), bits: 4)
        bw.write(UInt64(yi), bits: 4)
        bw.write(UInt64(sigI), bits: 2)
        bw.write(UInt64(lQ), bits: 4)
        bw.write(UInt64(aQ), bits: 4)
        bw.write(UInt64(bQ), bits: 4)
        count += 1
    }
    while count < 3 {
        bw.write(0, bits: 22)
        count += 1
    }

    // 3 Lepton splats (luma-only) — 15 bits each: x4 y4 σ2 L5.
    count = 0
    for s in splats {
        if !s.isLepton { continue }
        if count >= 3 { break }
        let xi = clampi(Int(s.x * 15.0 + 0.5), lo: 0, hi: 15)
        let yi = clampi(Int(s.y * 15.0 + 0.5), lo: 0, hi: 15)
        let sigI = sigmaIndex(s.sigma)
        let lQ = quant(s.l, lo: -0.8, hi: 0.8, bits: 5)
        bw.write(UInt64(xi), bits: 4)
        bw.write(UInt64(yi), bits: 4)
        bw.write(UInt64(sigI), bits: 2)
        bw.write(UInt64(lQ), bits: 5)
        count += 1
    }
    while count < 3 {
        bw.write(0, bits: 15)
        count += 1
    }

    bw.write(0, bits: 1) // reserved
    return bw.bytes()
}

private func unpackV4(_ hash: [UInt8]) -> (mL: Double, mA: Double, mB: Double, splats: [Splat]) {
    var br = BitReader(data: hash)
    let meanMap = UInt16(br.read(16))
    let (mL, mA, mB) = unpackMean(meanMap)
    var splats = [Splat]()

    // 3 Baryon splats — 22 bits each (x4 y4 σ2 L4 A4 B4).
    for _ in 0 ..< 3 {
        let xi = br.read(4)
        let yi = br.read(4)
        let sigI = br.read(2)
        let lQ = br.read(4)
        let aQ = br.read(4)
        let bQ = br.read(4)
        if lQ == 0, aQ == 0, bQ == 0, xi == 0, yi == 0 {
            continue
        }
        splats.append(Splat(
            x: Double(xi) / 15.0,
            y: Double(yi) / 15.0,
            sigma: sigmaValues[Int(sigI)],
            l: unquant(lQ, lo: -0.8, hi: 0.8, bits: 4),
            a: unquant(aQ, lo: -0.4, hi: 0.4, bits: 4),
            b: unquant(bQ, lo: -0.4, hi: 0.4, bits: 4),
            isLepton: false,
        ))
    }
    // 3 Lepton splats — 15 bits each (x4 y4 σ2 L5), luma-only.
    for _ in 0 ..< 3 {
        let xi = br.read(4)
        let yi = br.read(4)
        let sigI = br.read(2)
        let lQ = br.read(5)
        if lQ == 0, xi == 0, yi == 0 {
            continue
        }
        splats.append(Splat(
            x: Double(xi) / 15.0,
            y: Double(yi) / 15.0,
            sigma: sigmaValues[Int(sigI)],
            l: unquant(lQ, lo: -0.8, hi: 0.8, bits: 5),
            a: 0,
            b: 0,
            isLepton: true,
        ))
    }
    return (mL, mA, mB, splats)
}

// MARK: - Bit-stream helpers

private struct BitWriter {
    var buf: [UInt8] = []
    var acc: UInt64 = 0
    var n: UInt = 0

    mutating func write(_ u: UInt64, bits: UInt) {
        acc = (acc << bits) | (u & ((1 << bits) - 1))
        n += bits
        while n >= 8 {
            let shift = n - 8
            buf.append(UInt8(truncatingIfNeeded: acc >> shift))
            n -= 8
        }
    }

    mutating func bytes() -> [UInt8] {
        if n > 0 {
            buf.append(UInt8(truncatingIfNeeded: acc << (8 - n)))
        }
        return buf
    }
}

private struct BitReader {
    let data: [UInt8]
    var pos: Int = 0
    var rem: UInt = 0
    var curr: UInt8 = 0

    mutating func read(_ bits: UInt) -> UInt64 {
        var bits = bits
        var val: UInt64 = 0
        while bits > 0 {
            if rem == 0 {
                if pos >= data.count {
                    return val << bits
                }
                curr = data[pos]
                pos += 1
                rem = 8
            }
            let take = min(rem, bits)
            let shift = rem - take
            let mask = UInt8((1 << take) - 1)
            let chunk = (curr >> shift) & mask
            val = (val << take) | UInt64(chunk)
            rem -= take
            bits -= take
        }
        return val
    }
}

// MARK: - Quantization

private func packMean(l: Double, a: Double, b: Double) -> UInt16 {
    let li = clampi(Int(l * 63.5), lo: 0, hi: 63)
    let ai = clampi(Int(((a + 0.2) / 0.4) * 31.5), lo: 0, hi: 31)
    let bi = clampi(Int(((b + 0.2) / 0.4) * 31.5), lo: 0, hi: 31)
    return UInt16((li << 10) | (ai << 5) | bi)
}

private func unpackMean(_ p: UInt16) -> (l: Double, a: Double, b: Double) {
    let li = (p >> 10) & 0x3F
    let ai = (p >> 5) & 0x1F
    let bi = p & 0x1F
    let l = Double(li) / 63.0
    let a = (Double(ai) / 31.0 * 0.4) - 0.2
    let b = (Double(bi) / 31.0 * 0.4) - 0.2
    return (l, a, b)
}

private func quant(_ v: Double, lo: Double, hi: Double, bits: Int) -> Int {
    let steps = Double((1 << bits) - 1)
    let norm = (v - lo) / (hi - lo)
    let i = Int(norm * steps + 0.5)
    return clampi(i, lo: 0, hi: Int(steps))
}

private func unquant(_ v: UInt64, lo: Double, hi: Double, bits: Int) -> Double {
    let steps = Double((1 << bits) - 1)
    return (Double(v) / steps) * (hi - lo) + lo
}

// MARK: - Splat rendering

private func addSplatToGrid(_ grid: inout [Double], s: Splat, w: Int, h: Int) {
    let si = sigmaIndex(s.sigma)
    let hw = tables.kernelHW[si]
    let cx = Int(s.x * Double(w))
    let cy = Int(s.y * Double(h))
    let y0 = clampi(cy - hw, lo: 0, hi: h - 1)
    let y1 = clampi(cy + hw, lo: 0, hi: h - 1)
    let x0 = clampi(cx - hw, lo: 0, hi: w - 1)
    let x1 = clampi(cx + hw, lo: 0, hi: w - 1)
    for y in y0 ... y1 {
        let dy = y - cy
        let rowBase = y * w * 3
        for x in x0 ... x1 {
            let dx = x - cx
            let dsq = dx * dx + dy * dy
            if dsq >= gaussTableMax { continue }
            let wVal = tables.gaussLUT[si][dsq]
            if wVal == 0 { continue }
            let idx = rowBase + x * 3
            grid[idx] += s.l * wVal
            grid[idx + 1] += s.a * wVal
            grid[idx + 2] += s.b * wVal
        }
    }
}

// MARK: - Image preprocessing

private func imageToOklabGrid(rgba: [UInt8], srcW: Int, srcH: Int,
                              w: Int, h: Int) -> [Double]
{
    var out = [Double](repeating: 0, count: w * h * 3)
    for y in 0 ..< h {
        let sy = (y * srcH + srcH / 2) / h
        for x in 0 ..< w {
            let sx = (x * srcW + srcW / 2) / w
            let p = (sy * srcW + sx) * 4
            let r = tables.srgbLinLUT[Int(rgba[p])]
            let g = tables.srgbLinLUT[Int(rgba[p + 1])]
            let b = tables.srgbLinLUT[Int(rgba[p + 2])]
            let (l, a, bb) = srgbLinToOklab(r: r, g: g, b: b)
            let idx = (y * w + x) * 3
            out[idx] = l
            out[idx + 1] = a
            out[idx + 2] = bb
        }
    }
    return out
}

private func computeMean(_ grid: [Double]) -> (Double, Double, Double) {
    var l = 0.0, a = 0.0, b = 0.0
    let n = Double(grid.count / 3)
    var i = 0
    while i < grid.count {
        l += grid[i]
        a += grid[i + 1]
        b += grid[i + 2]
        i += 3
    }
    return (l / n, a / n, b / n)
}

// MARK: - Colour space conversions

private func srgbLinToOklab(r: Double, g: Double, b: Double) -> (l: Double, a: Double, bb: Double) {
    let l1 = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
    let m1 = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
    let s1 = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
    let l_ = cbrtFast(l1)
    let m_ = cbrtFast(m1)
    let s_ = cbrtFast(s1)
    let l = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
    let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
    let bb = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
    return (l, a, bb)
}

private func oklabToSrgb(l: Double, a: Double, b: Double) -> (r: Double, g: Double, bl: Double) {
    var l_ = l + 0.3963377774 * a + 0.2158037573 * b
    var m_ = l - 0.1055613458 * a - 0.0638541728 * b
    var s_ = l - 0.0894841775 * a - 1.2914855480 * b
    l_ = l_ * l_ * l_
    m_ = m_ * m_ * m_
    s_ = s_ * s_ * s_
    let r = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_
    let g = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_
    let bl = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.7076147010 * s_
    return (linToSrgbFast(r), linToSrgbFast(g), linToSrgbFast(bl))
}
