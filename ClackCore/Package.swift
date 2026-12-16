// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClackCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // The contract: what a terminal session looks like to the UI. No dependencies.
        .library(name: "ClackTransport", targets: ["ClackTransport"]),
        // SSH implementation of the contract.
        .library(name: "ClackSSH", targets: ["ClackSSH"]),
        // Mosh (UDP state-sync) implementation of the contract, bootstrapped over SSH.
        // Independent implementation: no mosh code, no third-party dependencies.
        .library(name: "ClackMosh", targets: ["ClackMosh"]),
        .library(name: "ClackRex", targets: ["ClackRex"]),
        // SFTP v3 file access over an SSH `sftp` subsystem channel. Our own client.
        .library(name: "ClackSFTP", targets: ["ClackSFTP"]),
        .executable(name: "clack-cli", targets: ["clack-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.3"),
        // Apple's swift-nio-ssh 0.15.1, vendored with a small patch for RSA keys and
        // keyboard-interactive auth (Vendor/swift-nio-ssh/PATCHES.md): connection, key
        // exchange, auth, channels. OpenSSH private-key decryption is our own
        // (ClackSSH/OpenSSHKeyCipher.swift).
        .package(path: "Vendor/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
    ],
    targets: [
        .target(name: "ClackTransport"),
        .target(
            name: "ClackSSH",
            dependencies: [
                "ClackTransport",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                // RSA keys (also what the vendored NIOSSH signs RSA with).
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ]
        ),
        // AES from CommonCrypto, zlib and Network.framework from the OS. SwiftTerm (headless)
        // holds the client's copies of the server screen for diff bases and predictions.
        .target(name: "ClackMosh", dependencies: ["ClackTransport", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .binaryTarget(
            name: "GhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.1.0/ghostty-vt-1.1.0.xcframework.zip",
            checksum: "b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a"
        ),
        .target(name: "ClackRex", dependencies: [
            "ClackTransport", "ClackSSH",
            "GhosttyVt",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio"),
        ]),
        .testTarget(name: "ClackRexTests", dependencies: [
            "ClackRex", .product(name: "SwiftTerm", package: "SwiftTerm"),
        ], resources: [.copy("Fixtures")]),
        .target(name: "ClackSFTP", dependencies: ["ClackTransport", "ClackSSH"]),
        .executableTarget(name: "clack-cli", dependencies: ["ClackSSH", "ClackSFTP"]),
        .testTarget(name: "ClackTransportTests", dependencies: ["ClackTransport"]),
        .testTarget(
            name: "ClackSSHTests",
            dependencies: [
                "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm"),
                // For the in-process SSH server the client is tested against.
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOPosix", package: "swift-nio"),
                // For byte-level tests of the vendored swift-nio-ssh patch.
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ]
        ),
        .testTarget(
            name: "ClackMoshTests",
            dependencies: ["ClackMosh", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(name: "ClackSFTPTests", dependencies: ["ClackSFTP", "ClackSSH", "ClackTransport"]),
    ]
)
