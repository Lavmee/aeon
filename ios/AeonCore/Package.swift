// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AeonCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AeonCore", targets: ["AeonCore"])
    ],
    targets: [
        // Rust core built by scripts/build-ios-core.sh.
        .binaryTarget(name: "aeon_mobileFFI", path: "aeon_mobileFFI.xcframework"),
        // uniffi-generated bindings, kept in Swift 5 mode as generated.
        .target(
            name: "AeonFFI",
            dependencies: ["aeon_mobileFFI"],
            path: "Sources/AeonFFI",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                // DNS resolver config (hickory-resolver reads the system's servers).
                .linkedLibrary("resolv"),
            ]
        ),
        // Protocol types and a Swift-friendly API over the Rust client.
        .target(name: "AeonCore", dependencies: ["AeonFFI"], path: "Sources/AeonCore"),
        .testTarget(name: "AeonCoreTests", dependencies: ["AeonCore"], path: "Tests/AeonCoreTests"),
    ]
)
