// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SpliceCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // The contract: what a terminal session looks like to the UI. No dependencies.
        .library(name: "SpliceTransport", targets: ["SpliceTransport"]),
        // SSH implementation of the contract.
        .library(name: "SpliceSSH", targets: ["SpliceSSH"]),
        .executable(name: "splice-cli", targets: ["splice-cli"]),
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
        .target(name: "SpliceTransport"),
        .target(
            name: "SpliceSSH",
            dependencies: [
                "SpliceTransport",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(name: "splice-cli", dependencies: ["SpliceSSH"]),
        .testTarget(name: "SpliceTransportTests", dependencies: ["SpliceTransport"]),
        .testTarget(
            name: "SpliceSSHTests",
            dependencies: ["SpliceSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
    ]
)
