// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CCRemoteCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "CCRemoteCore", targets: ["CCRemoteCore"])
    ],
    targets: [
        // Rust core built by scripts/build-ios-core.sh.
        .binaryTarget(name: "cc_remote_mobileFFI", path: "cc_remote_mobileFFI.xcframework"),
        // uniffi-generated bindings, kept in Swift 5 mode as generated.
        .target(
            name: "CCRemoteFFI",
            dependencies: ["cc_remote_mobileFFI"],
            path: "Sources/CCRemoteFFI",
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
        .target(name: "CCRemoteCore", dependencies: ["CCRemoteFFI"], path: "Sources/CCRemoteCore"),
        .testTarget(name: "CCRemoteCoreTests", dependencies: ["CCRemoteCore"], path: "Tests/CCRemoteCoreTests"),
    ]
)
