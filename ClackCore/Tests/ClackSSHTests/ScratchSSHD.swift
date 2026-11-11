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
    /// The host key's .pub file.
    let hostKeyPath: String
    let user = NSUserName()

    static var scripts: URL {
        // <repo>/ClackCore/Tests/ClackSSHTests/ScratchSSHD.swift -> <repo>/tools/test-sshd
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/test-sshd")
    }

    /// `hostKeyType`: ed25519 or rsa (the server's only host key). `extraConfig`: more
    /// sshd_config lines.
    static func start(hostKeyType: String = "ed25519", extraConfig: String? = nil) throws -> ScratchSSHD {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("needs /usr/sbin/sshd") }
        let script = scripts.appendingPathComponent("start.sh").path
        guard FileManager.default.isExecutableFile(atPath: script) else { throw XCTSkip("missing \(script)") }
        var lastError = ""
        for _ in 0..<5 {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sshd-\(UUID().uuidString.prefix(8))")
            let port = Int.random(in: 40_000..<60_000)
            var environment = ["CLACK_TEST_SSHD_HOST_KEY_TYPE": hostKeyType]
            if let extraConfig { environment["CLACK_TEST_SSHD_EXTRA_CONFIG"] = extraConfig }
            let (status, out, err) = try run(script, [dir.path, "\(port)"], environment: environment)
            if status == 0 {
                var env: [String: String] = [:]
                for line in out.split(separator: "\n") {
                    let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                    if parts.count == 2 { env[parts[0]] = parts[1] }
                }
                guard let key = env["CLACK_TEST_LOCAL_SSHD_KEY"], let authorized = env["CLACK_TEST_LOCAL_SSHD_AUTHORIZED_KEYS"],
                      let hostKey = env["CLACK_TEST_LOCAL_SSHD_HOST_KEY"] else {
                    throw NSError(domain: "ScratchSSHD", code: 1, userInfo: [NSLocalizedDescriptionKey: "start.sh printed: \(out)"])
                }
                return ScratchSSHD(dir: dir, port: port, clientKeyPath: key, authorizedKeysPath: authorized, hostKeyPath: hostKey)
            }
            lastError = err
            _ = try? run(scripts.appendingPathComponent("stop.sh").path, [dir.path])
        }
        throw NSError(domain: "ScratchSSHD", code: 2, userInfo: [NSLocalizedDescriptionKey: "sshd did not start: \(lastError)"])
    }

    private init(dir: URL, port: Int, clientKeyPath: String, authorizedKeysPath: String, hostKeyPath: String) {
        self.dir = dir
        self.port = port
        self.clientKeyPath = clientKeyPath
        self.authorizedKeysPath = authorizedKeysPath
        self.hostKeyPath = hostKeyPath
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

    /// The key in its authorized_keys, as a credential.
    func credential() throws -> Credential {
        .privateKey(openSSH: try String(contentsOfFile: clientKeyPath, encoding: .utf8), passphrase: nil)
    }

    /// A key-auth host for it, by name (for jump hosts and messages).
    func host(_ name: String, command: String? = nil) -> HostProfile {
        HostProfile(name: name, hostname: "127.0.0.1", port: port, username: user, auth: .password, startupCommand: command)
    }

    /// The host key as `ssh-keygen -lf` prints its fingerprint.
    func hostKey() throws -> HostKey {
        let line = try String(contentsOfFile: hostKeyPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let algorithm = String(line.split(separator: " ").first ?? "")
        return HostKey(algorithm: algorithm, fingerprint: try Tools.keygenFingerprint(ofPublicKeyLine: line))
    }

    /// Every process below the listening sshd: its per-connection processes and theirs.
    func connectionProcesses() -> [pid_t] {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("listener.pid"), encoding: .utf8),
              let listener = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
        var found: [pid_t] = []
        var queue = [listener]
        while let parent = queue.popLast() {
            let children = ((try? Self.run("/usr/bin/pgrep", ["-P", "\(parent)"]).1) ?? "")
                .split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
            found += children
            queue += children
        }
        return found
    }

    /// Kills its per-connection processes (every open connection drops; it keeps listening).
    func dropConnections() {
        connectionProcesses().forEach { kill($0, SIGKILL) }
    }

    private static func run(_ path: String, _ arguments: [String], environment: [String: String] = [:]) throws -> (Int32, String, String) {
        let process = Process()
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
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
