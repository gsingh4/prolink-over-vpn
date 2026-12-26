// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProLinkBridge",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "BridgeKit"),
        .executableTarget(name: "ProLinkBridge", dependencies: ["BridgeKit"]),
        .testTarget(name: "BridgeKitTests", dependencies: ["BridgeKit"]),
    ]
)
