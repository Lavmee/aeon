// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CCRemoteMenu",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "CCRemoteMenu", path: "Sources/CCRemoteMenu")
    ]
)
