// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskCove",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CoveCore"),
        .executableTarget(name: "DiskCove", dependencies: ["CoveCore"]),
        .testTarget(name: "CoveCoreTests", dependencies: ["CoveCore"])
    ]
)
