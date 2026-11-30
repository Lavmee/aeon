// swift-tools-version: 6.0
import PackageDescription

// The chat of the app. The official app's is ForeskoChatSDK, a private package used only in the
// official build, which can't be opened; every other build gets the open chat in this package,
// under the same names, so the app's code is the same for both. AEON_CHAT_SDK=1 when the manifest is
// read picks the SDK: the TestFlight and iOS workflows set it, and Xcode sees it after
// `launchctl setenv AEON_CHAT_SDK 1` and a restart (File › Packages › Reset Package Caches after a
// switch). ForeskoChatSDK is UIKit, for iOS only: the Mac app takes the open chat in every build.
let usesSDK = Context.environment["AEON_CHAT_SDK"] == "1"

let package = Package(
    name: "AeonChat",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AeonChat", targets: ["AeonChat"])
    ],
    dependencies: usesSDK
        ? [.package(url: "https://github.com/Foresko/ForeskoChatSDK.git", .upToNextMinor(from: "0.4.15"))]
        : [],
    targets: [
        .target(
            name: "AeonChat",
            dependencies: usesSDK
                ? [.product(name: "ForeskoChatSDK", package: "ForeskoChatSDK", condition: .when(platforms: [.iOS]))]
                : [],
            // The open chat's few words, in English with their Russian.
            resources: [.process("Resources")],
            swiftSettings: usesSDK ? [.define("AEON_CHAT_SDK", .when(platforms: [.iOS]))] : []
        )
    ]
)
