// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AeonCore",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AeonCore", targets: ["AeonCore"]),
        // What the notification service extension needs, without the Rust core: it opens pushes
        // that came through the push relay, in the little memory iOS gives an extension.
        .library(name: "AeonPush", targets: ["AeonPush"]),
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
        // Its few texts a person sees (the sync plan's lines, an old Mac's refusal) are English, and
        // their Russian is in its own String Catalog.
        .target(name: "AeonCore", dependencies: ["AeonFFI"], path: "Sources/AeonCore", resources: [.process("Resources")]),
        .target(name: "AeonPush", path: "Sources/AeonPush"),
        // The parity test reads its fixtures by their path: the daemon's tests write them too.
        .testTarget(name: "AeonCoreTests", dependencies: ["AeonCore", "AeonPush"], path: "Tests/AeonCoreTests",
                    exclude: ["Fixtures"]),
    ]
)
