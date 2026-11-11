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
        // SFTP v3 file access over an SSH `sftp` subsystem channel. Our own client.
        .library(name: "ClackSFTP", targets: ["ClackSFTP"]),
        .executable(name: "clack-cli", targets: ["clack-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.3"),
        // Apple's upstream (not a fork): connection, key exchange, auth, channels.
        // OpenSSH private-key decryption is our own (ClackSSH/OpenSSHKeyCipher.swift).
        .package(url: "https://github.com/apple/swift-nio-ssh.git", from: "0.15.1"),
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
            ]
        ),
        // AES from CommonCrypto, zlib and Network.framework from the OS. SwiftTerm (headless)
        // holds the client's copies of the server screen for diff bases and predictions.
        .target(name: "ClackMosh", dependencies: ["ClackTransport", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]),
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
            ]
        ),
        .testTarget(
            name: "ClackMoshTests",
            dependencies: ["ClackMosh", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(name: "ClackSFTPTests", dependencies: ["ClackSFTP", "ClackSSH", "ClackTransport"]),
    ]
)
