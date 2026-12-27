// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TidyBeacon",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CoveCore"),
        .executableTarget(name: "TidyBeacon", dependencies: ["CoveCore"], path: "Sources/DiskCove"),
        .testTarget(name: "CoveCoreTests", dependencies: ["CoveCore"])
    ]
)
