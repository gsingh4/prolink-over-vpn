// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProLinkBridge",
    platforms: [.macOS(.v13)],
    targets: [
        // The bridge itself, the command that runs it as root, and the app.
        .target(name: "BridgeCore"),
        .executableTarget(name: "prolink-bridge", dependencies: ["BridgeCore"], path: "Sources/BridgeTool"),
        .target(name: "BridgeKit", dependencies: ["BridgeCore"]),
        .executableTarget(name: "ProLinkBridge", dependencies: ["BridgeKit", "BridgeCore"]),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore"], resources: [.copy("golden.json")]),
        .testTarget(name: "BridgeKitTests", dependencies: ["BridgeKit", "BridgeCore", "prolink-bridge"]),
        .testTarget(name: "ProLinkBridgeTests", dependencies: ["ProLinkBridge", "BridgeKit", "BridgeCore"]),
    ]
)
