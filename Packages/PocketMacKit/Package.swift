// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PocketMacKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "PocketMacProtocol", targets: ["PocketMacProtocol"]),
        .library(name: "PocketMacTransport", targets: ["PocketMacTransport"]),
    ],
    targets: [
        .target(name: "PocketMacProtocol"),
        // Network.framework wrapper. Compiles to an empty module on Linux.
        .target(name: "PocketMacTransport", dependencies: ["PocketMacProtocol"]),
        .testTarget(name: "PocketMacProtocolTests", dependencies: ["PocketMacProtocol"]),
    ]
)
