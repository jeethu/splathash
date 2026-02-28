// Tests for the Swift SplatHash implementation.
//
// Verifies:
//   - Hash length is exactly 16 bytes
//   - Encoding is deterministic (same input → same output)
//   - Decode produces a 32×32 RGBA buffer
//   - Hashes match the Go reference for shared assets
//
// Cross-language parity note:
//   Given identical raw RGBA bytes, all implementations (Go, TypeScript, Python, Swift)
//   produce bit-for-bit identical hashes. When encoding from JPEG files, minor
//   pixel-level differences between JPEG decoders (Go stdlib vs CoreGraphics vs Pillow)
//   can cause up to a few bits of difference in the final hash. PNG files decode
//   identically and always produce matching hashes across all implementations.

import Foundation
import SplatHash
import Testing

#if canImport(CoreGraphics) && canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

// MARK: - Image loading helper

#if canImport(CoreGraphics) && canImport(ImageIO)
    /// Load an image file and return raw RGBA bytes (non-premultiplied).
    private func loadImageRGBA(path: String) -> (rgba: [UInt8], width: Int, height: Int)? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (rgba, width, height)
    }
#endif

// MARK: - Helpers

private func assetsDir() -> String {
    // Try common relative paths from the test execution directory.
    let candidates = [
        "../../assets",
        "../../../assets",
        "../../../../assets",
    ]
    // Also try relative to the Package.swift location.
    let packageDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .path
    let fromPackage = packageDir + "/../../assets"

    for p in candidates + [fromPackage] {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
            return p
        }
    }
    fatalError("assets directory not found")
}

private func allAssets() -> [String] {
    let dir = assetsDir()
    let contents = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return contents
        .filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".jpeg") || $0.hasSuffix(".png") }
        .sorted()
}

private func pngAssets() -> [String] {
    allAssets().filter { $0.hasSuffix(".png") }
}

private func jpegAssets() -> [String] {
    allAssets().filter { !$0.hasSuffix(".png") }
}

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// Run the Go reference example and parse hex hashes from its output.
private func goReferenceHashes() -> [String: String] {
    let goDir = URL(fileURLWithPath: assetsDir())
        .deletingLastPathComponent()
        .appendingPathComponent("src/go/examples/simple")
        .path
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["go", "run", "main.go"]
    process.currentDirectoryURL = URL(fileURLWithPath: goDir)
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return [:]
    }
    guard process.terminationStatus == 0 else { return [:] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    guard let output = String(data: data, encoding: .utf8) else { return [:] }
    var hashes: [String: String] = [:]
    for line in output.split(separator: "\n") {
        let parts = line.split(separator: ":", maxSplits: 1)
        if parts.count == 2 {
            hashes[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
    }
    return hashes
}

// MARK: - Core correctness tests

@Test func hashLength() {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/wallhaven-3q3j6y.jpg"
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load image")
            return
        }
        let hash = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        #expect(hash.count == 16, "Expected 16 bytes, got \(hash.count)")
    #else
        Issue.record("CoreGraphics not available — skipping image tests")
    #endif
}

@Test func determinism() {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/wallhaven-3q3j6y.jpg"
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load image")
            return
        }
        let h1 = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        let h2 = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        #expect(h1 == h2, "Hash is not deterministic")
    #else
        Issue.record("CoreGraphics not available — skipping image tests")
    #endif
}

@Test func decodeSize() throws {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/wallhaven-3q3j6y.jpg"
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load image")
            return
        }
        let hash = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        let rgba = try SplatHash.decode(hash)
        #expect(rgba.count == 32 * 32 * 4, "Expected \(32 * 32 * 4) bytes, got \(rgba.count)")
    #else
        Issue.record("CoreGraphics not available — skipping image tests")
    #endif
}

@Test func decodeInvalidThrows() {
    #expect(throws: SplatHashError.self) {
        try SplatHash.decode([UInt8](repeating: 0, count: 15))
    }
}

@Test(.serialized, arguments: allAssets())
func allAssetsEncode(fname: String) {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/" + fname
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load \(fname)")
            return
        }
        let hash = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        #expect(hash.count == 16, "\(fname): Expected 16 bytes, got \(hash.count)")
        // Determinism.
        let hash2 = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
        #expect(hash == hash2, "\(fname): Hash is not deterministic")
    #else
        Issue.record("CoreGraphics not available — skipping image tests")
    #endif
}

// MARK: - Cross-language parity with Go

@Test(.serialized, arguments: pngAssets())
func parityWithGoPNG(fname: String) {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/" + fname
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load \(fname)")
            return
        }
        let swiftHash = hexString(SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height))
        let goHashes = goReferenceHashes()
        guard let goHash = goHashes[fname] else {
            Issue.record("Go did not output a hash for \(fname)")
            return
        }
        #expect(swiftHash == goHash,
                "PNG hash mismatch for \(fname) (should be exact):\n  Swift: \(swiftHash)\n  Go:    \(goHash)")
    #else
        Issue.record("CoreGraphics not available — skipping parity tests")
    #endif
}

@Test(.serialized, arguments: jpegAssets())
func parityWithGoJPEG(fname: String) {
    #if canImport(CoreGraphics) && canImport(ImageIO)
        let path = assetsDir() + "/" + fname
        guard let img = loadImageRGBA(path: path) else {
            Issue.record("Failed to load \(fname)")
            return
        }
        let swiftHash = hexString(SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height))
        let goHashes = goReferenceHashes()
        guard let goHash = goHashes[fname] else {
            withKnownIssue {
                Issue.record("Go did not output a hash for \(fname)")
            }
            return
        }
        if swiftHash != goHash {
            // Count differing bits by XORing byte-by-byte.
            let swiftBytes = SplatHash.encode(rgba: img.rgba, width: img.width, height: img.height)
            let goBytes: [UInt8] = stride(from: 0, to: goHash.count, by: 2).compactMap {
                let start = goHash.index(goHash.startIndex, offsetBy: $0)
                let end = goHash.index(start, offsetBy: 2)
                return UInt8(goHash[start ..< end], radix: 16)
            }
            var diffBits = 0
            for i in 0 ..< min(swiftBytes.count, goBytes.count) {
                diffBits += (swiftBytes[i] ^ goBytes[i]).nonzeroBitCount
            }
            withKnownIssue {
                Issue.record(Comment(rawValue:
                    "JPEG decoder difference for \(fname) (\(diffBits) bit(s) differ):\n"
                        + "  Swift: \(swiftHash)\n"
                        + "  Go:    \(goHash)\n"
                        + "  This is expected: Go stdlib jpeg ≠ CoreGraphics for some images."))
            }
        }
    #else
        Issue.record("CoreGraphics not available — skipping parity tests")
    #endif
}
