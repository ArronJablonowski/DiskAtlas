// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskAtlas",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "DiskAtlas", targets: ["DiskAtlas"])],
    targets: [
        .target(name: "DiskAtlasCore"),
        .executableTarget(name: "DiskAtlas", dependencies: ["DiskAtlasCore"]),
        .testTarget(name: "DiskAtlasCoreTests", dependencies: ["DiskAtlasCore"])
    ]
)
