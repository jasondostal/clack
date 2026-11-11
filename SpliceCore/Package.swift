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
    ],
    targets: [
        .target(name: "SpliceTransport"),
        .target(
            name: "SpliceSSH",
            dependencies: ["SpliceTransport", .product(name: "Citadel", package: "Citadel")]
        ),
        .executableTarget(name: "splice-cli", dependencies: ["SpliceSSH"]),
        .testTarget(name: "SpliceTransportTests", dependencies: ["SpliceTransport"]),
        .testTarget(
            name: "SpliceSSHTests",
            dependencies: ["SpliceSSH", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
    ]
)
