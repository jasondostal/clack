import Foundation
import ClackTransport
import XCTest

/// A real OpenSSH sshd for one test, started by tools/test-sshd/start.sh in a fresh temp
/// directory: 127.0.0.1 on a random high port, the current user, pubkey auth only, no
/// root. Skips the test when there is no /usr/sbin/sshd. Always `stop()` it.
final class ScratchSSHD {
    let dir: URL
    let port: Int
    let clientKeyPath: String
    let authorizedKeysPath: String
    let user = NSUserName()

    static var scripts: URL {
        // <repo>/ClackCore/Tests/ClackSSHTests/ScratchSSHD.swift -> <repo>/tools/test-sshd
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/test-sshd")
    }

    static func start() throws -> ScratchSSHD {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("needs /usr/sbin/sshd") }
        let script = scripts.appendingPathComponent("start.sh").path
        guard FileManager.default.isExecutableFile(atPath: script) else { throw XCTSkip("missing \(script)") }
        var lastError = ""
        for _ in 0..<5 {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sshd-\(UUID().uuidString.prefix(8))")
            let port = Int.random(in: 40_000..<60_000)
            let (status, out, err) = try run(script, [dir.path, "\(port)"])
            if status == 0 {
                var env: [String: String] = [:]
                for line in out.split(separator: "\n") {
                    let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                    if parts.count == 2 { env[parts[0]] = parts[1] }
                }
                guard let key = env["CLACK_TEST_LOCAL_SSHD_KEY"], let authorized = env["CLACK_TEST_LOCAL_SSHD_AUTHORIZED_KEYS"] else {
                    throw NSError(domain: "ScratchSSHD", code: 1, userInfo: [NSLocalizedDescriptionKey: "start.sh printed: \(out)"])
                }
                return ScratchSSHD(dir: dir, port: port, clientKeyPath: key, authorizedKeysPath: authorized)
            }
            lastError = err
            _ = try? run(scripts.appendingPathComponent("stop.sh").path, [dir.path])
        }
        throw NSError(domain: "ScratchSSHD", code: 2, userInfo: [NSLocalizedDescriptionKey: "sshd did not start: \(lastError)"])
    }

    private init(dir: URL, port: Int, clientKeyPath: String, authorizedKeysPath: String) {
        self.dir = dir
        self.port = port
        self.clientKeyPath = clientKeyPath
        self.authorizedKeysPath = authorizedKeysPath
    }

    /// Adds a public key line to authorized_keys (sshd reads it at every login).
    func authorize(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: authorizedKeysPath))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    func profile(command: String? = nil) -> HostProfile {
        HostProfile(name: "scratch-sshd", hostname: "127.0.0.1", port: port, username: user, auth: .password,
                    startupCommand: command)
    }

    func stop() {
        _ = try? Self.run(Self.scripts.appendingPathComponent("stop.sh").path, [dir.path])
    }

    private static func run(_ path: String, _ arguments: [String]) throws -> (Int32, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let error = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self), String(decoding: error, as: UTF8.self))
    }
}
