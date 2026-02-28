# SplatHash — Swift

Swift implementation of [SplatHash](https://github.com/junevm/splathash): compress any image to 16 bytes and reconstruct it.

Verified for bit-for-bit parity against the Go reference implementation.

## Requirements

- Swift 6.2+
- macOS 13+ (for image loading in examples/tests via CoreGraphics)

The core `SplatHash` library is pure Swift with no platform dependencies.

## Installation

### Swift Package Manager

Add to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/junevm/splathash.git", from: "1.0.0"),
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "SplatHash", package: "splathash"),
        ]
    ),
]
```

## Usage

```swift
import SplatHash

// Encode: raw RGBA bytes → 16-byte hash
let hash = SplatHash.encode(rgba: rgbaBytes, width: width, height: height)
// hash is [UInt8] of length 16

// Decode: 16-byte hash → 32×32 RGBA pixels
let preview = try SplatHash.decode(hash)
// preview is [UInt8] of length 4096 (32×32×4 RGBA)
```

See [`Examples/main.swift`](Examples/main.swift) for a complete working example that encodes a directory of images using CoreGraphics for image loading.

## API

### `encode(rgba:width:height:) -> [UInt8]`

Encodes raw RGBA pixel data to a 16-byte SplatHash. The output is always exactly 16 bytes.

### `decode(_:) throws(SplatHashError) -> [UInt8]`

Decodes a 16-byte SplatHash to a 32×32 RGBA pixel buffer (4096 bytes). Throws `SplatHashError.invalidHash` if the input is not exactly 16 bytes.

## How It Works

SplatHash fits an image into 16 bytes by:

1. Downscaling to a 32×32 Oklab grid
2. Quantizing the mean color (16 bits)
3. Greedy search for 6 Gaussian splat positions and sizes
4. Ridge Regression to find optimal colors for all 6 splats simultaneously
5. Bit-packing everything into 128 bits

See [ALGORITHM.md](https://github.com/junevm/splathash/blob/main/ALGORITHM.md) for the full technical specification.

## Testing

```bash
swift test
```

Or via mise from the repo root:

```bash
mise run test:swift
```
