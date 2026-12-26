// swift-tools-version: 5.9
// Measures the original Swift core with the same scenarios as the Rust benchmarks. Not part of the app.
import PackageDescription

let package = Package(
    name: "SwiftBaseline",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "MinimalAD", path: "../..")],
    targets: [
        .executableTarget(name: "SwiftBaseline", dependencies: [.product(name: "MinimalADCore", package: "MinimalAD")])
    ]
)
