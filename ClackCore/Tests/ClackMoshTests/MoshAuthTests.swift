import Foundation
import ClackSSH
import ClackTransport
import XCTest
@testable import ClackMosh

/// The mosh bootstrap's SSH login gets the new auth paths too: an RSA key (against a real
/// OpenSSH sshd whose host key is RSA, plus a local mosh-server), and the
/// keyboard-interactive responder of the connect call (it reaches the launcher, which signs
/// in with ClackSSH in the same task; ClackSSHTests covers the prompts themselves).
final class MoshAuthTests: XCTestCase {
    private static var scripts: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/test-sshd")
    }

    private static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testMoshBootstrapsWithAnRSAKeyOnAnRSAOnlyHost() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("needs /usr/sbin/sshd") }
        guard ["/opt/homebrew/bin/mosh-server", "/usr/local/bin/mosh-server", "/usr/bin/mosh-server"]
                .contains(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("needs a local mosh-server")
        }
        var started: (dir: URL, port: Int)?
        for _ in 0..<5 where started == nil {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sshd-\(UUID().uuidString.prefix(8))")
            let port = Int.random(in: 40_000..<60_000)
            let start = Self.scripts.appendingPathComponent("start.sh").path
            if try Self.run(start, [dir.path, "\(port)"], environment: ["CLACK_TEST_SSHD_HOST_KEY_TYPE": "rsa"]).0 == 0 {
                started = (dir, port)
            } else {
                _ = try? Self.run(Self.scripts.appendingPathComponent("stop.sh").path, [dir.path])
            }
        }
        let (dir, port) = try XCTUnwrap(started, "the local sshd did not start")
        defer { _ = try? Self.run(Self.scripts.appendingPathComponent("stop.sh").path, [dir.path]) }

        // A throwaway RSA key, made now, authorized on the throwaway sshd.
        let keyPath = dir.appendingPathComponent("id_rsa_test").path
        let (status, _) = try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", "3072", "-N", "", "-C", "clack mosh rsa", "-f", keyPath])
        XCTAssertEqual(status, 0)
        let authorized = try FileHandle(forWritingTo: dir.appendingPathComponent("authorized_keys"))
        try authorized.seekToEnd()
        try authorized.write(contentsOf: try Data(contentsOf: URL(fileURLWithPath: keyPath + ".pub")))
        try authorized.close()

        let profile = HostProfile(name: "scratch-sshd", hostname: "127.0.0.1", port: port, username: NSUserName(),
                                  auth: .password, carrier: .mosh)
        var options = MoshTestServer.options(networkTimeout: 30)
        options.server.locale = "LANG=en_US.UTF-8"  // macOS has no C.UTF-8
        let connectOptions = options
        let credential = Credential.privateKey(openSSH: try String(contentsOfFile: keyPath, encoding: .utf8), passphrase: nil)
        let seen = HostKeys()
        let transport = try await withTimeout(45, "mosh connect") {
            try await MoshTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                            knownHostKey: nil, validateHostKey: { key, _ in seen.add(key); return true },
                                            options: connectOptions)
        }
        XCTAssertEqual(seen.all.map(\.algorithm), ["ssh-rsa"])
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo mosh-rsa-$((40+2))\r".utf8))
        try await screen.waitForScreen(containing: "mosh-rsa-42", timeout: 20)
        try await transport.send(Data("exit\r".utf8))
        try await screen.waitForFinish(timeout: 20)
        await transport.close()
    }

    /// The connect call's responder is the one the launcher's SSH login sees.
    func testBootstrapLoginSeesTheResponder() async throws {
        struct Probe: MoshServerLauncher {
            func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply {
                let responder = try XCTUnwrap(KeyboardInteractive.responder, "no responder in the launcher")
                let answers = try await responder(KeyboardInteractiveChallenge(prompts: [.init(text: "Code: ", echo: true)]))
                XCTAssertEqual(answers, ["from the app"])
                return MoshLaunchReply(output: "MOSH CONNECT 60007 QZBB1LsUSok0qYnqUKaA0w\n", sshServerAddress: "127.0.0.1")
            }
        }
        let host = HostProfile(name: "t", hostname: "localhost", username: "u", auth: .password)
        let asked = HostKeys()
        let info = try await KeyboardInteractive.$responder.withValue({ challenge in
            asked.add(HostKey(algorithm: challenge.prompts[0].text, fingerprint: ""))
            return ["from the app"]
        }) {
            try await MoshBootstrap.run(host: host, credential: .password("x"), size: TerminalSize(cols: 80, rows: 24),
                                        knownHostKey: nil, validateHostKey: { _, _ in true }, options: .default, launcher: Probe())
        }
        XCTAssertEqual(info.port, 60007)
        XCTAssertEqual(asked.all.count, 1)
    }
}

private final class HostKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [HostKey] = []
    func add(_ key: HostKey) { lock.withLock { keys.append(key) } }
    var all: [HostKey] { lock.withLock { keys } }
}
