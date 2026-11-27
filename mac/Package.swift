// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AeonMenu",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "AeonMenu", path: "Sources/AeonMenu")
    ]
)
