import CryptoKit
import Foundation
import ClackSSH
import ClackTransport
import XCTest
@testable import ClackMosh

/// The mosh bootstrap (SSH login, start mosh-server) with a key object instead of key
/// text: what a Secure Enclave key does. Against a throwaway local OpenSSH sshd
/// (tools/test-sshd) and a local mosh-server; skipped when either is missing.
final class MoshSigningKeyTests: XCTestCase {
    private static var scripts: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/test-sshd")
    }

    private static func run(_ script: String, _ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = scripts.appendingPathComponent(script)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testMoshBootstrapsWithAP256SigningKey() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("needs /usr/sbin/sshd") }
        guard ["/opt/homebrew/bin/mosh-server", "/usr/local/bin/mosh-server", "/usr/bin/mosh-server"]
                .contains(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("needs a local mosh-server")
        }
        var started: (dir: URL, port: Int)?
        for _ in 0..<5 where started == nil {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sshd-\(UUID().uuidString.prefix(8))")
            let port = Int.random(in: 40_000..<60_000)
            if try Self.run("start.sh", [dir.path, "\(port)"]).0 == 0 { started = (dir, port) }
            else { _ = try? Self.run("stop.sh", [dir.path]) }
        }
        let (dir, port) = try XCTUnwrap(started, "the local sshd did not start")
        defer { _ = try? Self.run("stop.sh", [dir.path]) }

        let key = SSHSigningKey(p256: P256.Signing.PrivateKey())
        let authorized = try FileHandle(forWritingTo: dir.appendingPathComponent("authorized_keys"))
        try authorized.seekToEnd()
        try authorized.write(contentsOf: Data((key.publicKeyLine(comment: "clack mosh p256") + "\n").utf8))
        try authorized.close()

        let profile = HostProfile(name: "scratch-sshd", hostname: "127.0.0.1", port: port, username: NSUserName(),
                                  auth: .password, carrier: .mosh)
        var options = MoshTestServer.options(networkTimeout: 30)
        options.server.locale = "LANG=en_US.UTF-8"  // macOS has no C.UTF-8
        let connectOptions = options
        let transport = try await withTimeout(45, "mosh connect") {
            try await MoshTransport.connect(host: profile, credential: .signingKey(key), size: TerminalSize(cols: 80, rows: 24),
                                            knownHostKey: nil, validateHostKey: { _, _ in true }, options: connectOptions)
        }
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo mosh-$((40+2))\r".utf8))
        try await screen.waitForScreen(containing: "mosh-42", timeout: 20)
        try await transport.send(Data("exit\r".utf8))
        try await screen.waitForFinish(timeout: 20)
        await transport.close()
    }
}
