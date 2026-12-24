// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MinimalAD",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MinimalADCore",
            targets: ["MinimalADCore"]
        ),
        .executable(
            name: "MinimalAD",
            targets: ["MinimalAD"]
        )
    ],
    targets: [
        .target(
            name: "MinimalADCore",
            path: "Sources/MinimalADCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security"),
                .linkedLibrary("z")
            ]
        ),
        .executableTarget(
            name: "MinimalAD",
            dependencies: ["MinimalADCore"],
            path: "Sources/MinimalAD",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Vision"),
                .linkedFramework("Carbon"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "MinimalADCoreTests",
            dependencies: ["MinimalADCore"],
            path: "Tests/MinimalADCoreTests"
        )
    ]
)
