// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SplatHash",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SplatHash", targets: ["SplatHash"]),
    ],
    targets: [
        .target(name: "SplatHash"),
        .executableTarget(
            name: "SplatHashExample",
            dependencies: ["SplatHash"],
            path: "Examples",
        ),
        .testTarget(
            name: "SplatHashTests",
            dependencies: ["SplatHash"],
        ),
    ],
)
