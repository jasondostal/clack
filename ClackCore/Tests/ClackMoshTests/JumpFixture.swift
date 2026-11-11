import Foundation
import ClackTransport
import XCTest

/// A throwaway OpenSSH sshd (tools/test-sshd/start.sh) on 127.0.0.1 at a random port,
/// for jump host tests in this target. Same as ClackSSHTests' ScratchSSHD, cut down.
/// Skips when there is no /usr/sbin/sshd. Always `stop()` it.
final class JumpFixture {
    let dir: URL
    let port: Int
    let keyPath: String

    private static var scripts: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/test-sshd")
    }

    static func start() throws -> JumpFixture {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("needs /usr/sbin/sshd") }
        for _ in 0..<5 {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sshd-\(UUID().uuidString.prefix(8))")
            let port = Int.random(in: 40_000..<60_000)
            if try run(scripts.appendingPathComponent("start.sh").path, [dir.path, "\(port)"]) == 0 {
                return JumpFixture(dir: dir, port: port, keyPath: dir.appendingPathComponent("id_ed25519").path)
            }
            _ = try? run(scripts.appendingPathComponent("stop.sh").path, [dir.path])
        }
        throw NSError(domain: "JumpFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "sshd did not start"])
    }

    private init(dir: URL, port: Int, keyPath: String) {
        self.dir = dir
        self.port = port
        self.keyPath = keyPath
    }

    func credential() throws -> Credential {
        .privateKey(openSSH: try String(contentsOfFile: keyPath, encoding: .utf8), passphrase: nil)
    }

    func host(_ name: String, carrier: Carrier = .ssh) -> HostProfile {
        HostProfile(name: name, hostname: "127.0.0.1", port: port, username: NSUserName(), auth: .password, carrier: carrier)
    }

    func stop() {
        _ = try? Self.run(Self.scripts.appendingPathComponent("stop.sh").path, [dir.path])
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
