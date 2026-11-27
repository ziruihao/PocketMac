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
        .library(name: "PocketMacCrypto", targets: ["PocketMacCrypto"]),
        .library(name: "PocketMacConnectivity", targets: ["PocketMacConnectivity"]),
        .library(name: "PocketMacCloud", targets: ["PocketMacCloud"]),
        .library(name: "PocketMacTransport", targets: ["PocketMacTransport"]),
    ],
    dependencies: [
        // Only linked on Linux, where CryptoKit is unavailable; Apple builds use CryptoKit.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0"),
    ],
    targets: [
        .target(name: "PocketMacProtocol"),
        // Noise KK handshake and authenticated datagram encryption with per-device keys.
        .target(
            name: "PocketMacCrypto",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        // STUN/TURN/ICE over BSD UDP sockets and the encrypted channel on top. Portable to Linux.
        .target(
            name: "PocketMacConnectivity",
            dependencies: [
                "PocketMacProtocol",
                "PocketMacCrypto",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        // CloudKit device registry and signaling, Keychain identity, TURN credentials (Apple platforms).
        .target(name: "PocketMacCloud", dependencies: ["PocketMacConnectivity", "PocketMacCrypto"]),
        // Network.framework wrapper. Compiles to an empty module on Linux.
        .target(name: "PocketMacTransport", dependencies: ["PocketMacProtocol"]),
        .testTarget(name: "PocketMacProtocolTests", dependencies: ["PocketMacProtocol"]),
        .testTarget(name: "PocketMacCryptoTests", dependencies: ["PocketMacCrypto"]),
        .testTarget(name: "PocketMacConnectivityTests", dependencies: ["PocketMacConnectivity", "PocketMacCrypto", "PocketMacProtocol"]),
    ]
)
