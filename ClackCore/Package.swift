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
        .executable(name: "clack-cli", targets: ["clack-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.3"),
        // Used directly (not only through Citadel) for the connection, PTY and channel
        // requests. Same fork and range Citadel pins, so resolution doesn't change.
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
    ],
    targets: [
        .target(name: "ClackTransport"),
        .target(
            name: "ClackSSH",
            dependencies: [
                "ClackTransport",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        // AES from CommonCrypto, zlib and Network.framework from the OS. SwiftTerm (headless)
        // holds the client's copies of the server screen for diff bases and predictions.
        .target(name: "ClackMosh", dependencies: ["ClackTransport", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "clack-cli", dependencies: ["ClackSSH"]),
        .testTarget(name: "ClackTransportTests", dependencies: ["ClackTransport"]),
        .testTarget(
            name: "ClackSSHTests",
            dependencies: ["ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(
            name: "ClackMoshTests",
            dependencies: ["ClackMosh", "ClackSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
    ]
)
