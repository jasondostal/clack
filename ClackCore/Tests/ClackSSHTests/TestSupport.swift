import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

// MARK: - Environment

/// Integration target, from env vars only (never hardcode a host, user or key path here).
///   CLACK_TEST_HOST, CLACK_TEST_USER        — needed by every integration test
///   CLACK_TEST_KEY                           — private key authorized on that server
///   CLACK_TEST_PORT (default 22)
///   CLACK_TEST_KEY_PASSPHRASE                — if CLACK_TEST_KEY is encrypted
struct TestServer {
    let host: String
    let port: Int
    let user: String
    let keyPath: String?
    let passphrase: String?

    static func fromEnvironment() throws -> TestServer {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["CLACK_TEST_HOST"], !host.isEmpty, let user = env["CLACK_TEST_USER"], !user.isEmpty else {
            throw XCTSkip("set CLACK_TEST_HOST and CLACK_TEST_USER to run SSH integration tests")
        }
        let port = env["CLACK_TEST_PORT"].flatMap(Int.init) ?? 22
        let key = env["CLACK_TEST_KEY"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
        return TestServer(host: host, port: port, user: user, keyPath: key, passphrase: env["CLACK_TEST_KEY_PASSPHRASE"])
    }

    /// The authorized key as a credential. Fails (not skips) on an encrypted key without a
    /// passphrase: the gate was asked for, so it must not go quietly green.
    func credential() throws -> Credential {
        guard let keyPath else { throw XCTSkip("set CLACK_TEST_KEY to run authenticated SSH integration tests") }
        let text = try String(contentsOfFile: keyPath, encoding: .utf8)
        if passphrase == nil, (try? PrivateKeyParser.Container(text: text))?.isEncrypted == true {
            XCTFail("CLACK_TEST_KEY is passphrase-protected; set CLACK_TEST_KEY_PASSPHRASE (or point CLACK_TEST_KEY at an unencrypted test key)")
            throw XCTSkip("encrypted test key without passphrase")
        }
        return .privateKey(openSSH: text, passphrase: passphrase)
    }

    func profile(command: String? = nil) -> HostProfile {
        HostProfile(name: "test", hostname: host, port: port, username: user, auth: .password, startupCommand: command)
    }
}

/// A throwaway OpenSSH sshd on this machine that the tests may freeze (SIGSTOP), from env vars:
///   CLACK_TEST_LOCAL_SSHD_PORT   — it listens on 127.0.0.1 at this port
///   CLACK_TEST_LOCAL_SSHD_PID    — pid of the listening `sshd -D` (per-connection processes are its children)
///   CLACK_TEST_LOCAL_SSHD_KEY    — unencrypted private key in its authorized_keys
///   CLACK_TEST_LOCAL_SSHD_USER   — login name (default: the current user)
///   CLACK_TEST_LOCAL_SSHD_RSA_ONLY_PORT — optional second local sshd whose only HostKey is RSA
///   CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT — optional local sshd offering only keyboard-interactive
/// Never point this at a shared server. A non-root sshd only logs in its own user; run e.g.
///   /usr/sbin/sshd -D -e -f <config>   with Port, ListenAddress 127.0.0.1, HostKey,
///   AuthorizedKeysFile, PidFile, UsePAM no, StrictModes no and PerSourcePenalties no.
struct LocalSSHD {
    let port: Int
    let pid: pid_t
    let keyPath: String
    let user: String

    static func fromEnvironment() throws -> LocalSSHD {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CLACK_TEST_LOCAL_SSHD_PORT"].flatMap(Int.init),
              let pid = env["CLACK_TEST_LOCAL_SSHD_PID"].flatMap(Int32.init),
              let key = env["CLACK_TEST_LOCAL_SSHD_KEY"], !key.isEmpty
        else {
            throw XCTSkip("set CLACK_TEST_LOCAL_SSHD_PORT, CLACK_TEST_LOCAL_SSHD_PID and CLACK_TEST_LOCAL_SSHD_KEY to run local-sshd tests")
        }
        let user = env["CLACK_TEST_LOCAL_SSHD_USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        return LocalSSHD(port: port, pid: pid, keyPath: (key as NSString).expandingTildeInPath, user: user)
    }

    func credential() throws -> Credential {
        .privateKey(openSSH: try String(contentsOfFile: keyPath, encoding: .utf8), passphrase: nil)
    }

    func profile(command: String? = nil) -> HostProfile {
        HostProfile(name: "local-sshd", hostname: "127.0.0.1", port: port, username: user, auth: .password, startupCommand: command)
    }

    /// Every process below the listener: one subtree per open connection.
    func connectionProcesses() -> [pid_t] {
        var found: [pid_t] = []
        var queue = [pid]
        while let parent = queue.popLast() {
            let children = ((try? Tools.run("/usr/bin/pgrep", ["-P", "\(parent)"])) ?? "")
                .split(separator: "\n").compactMap { pid_t($0) }
            found += children
            queue += children
        }
        return found
    }
}

// MARK: - Processes / temp files

enum Tools {
    static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "Tools", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(path) \(arguments.joined(separator: " ")) exited \(process.terminationStatus)"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func requireSSHKeygen() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else {
            throw XCTSkip("needs /usr/bin/ssh-keygen")
        }
    }

    static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clack-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Generates a key with ssh-keygen into a fresh temp dir. Returns (private text, public line).
    /// `format`: ssh-keygen's -m (PEM, PKCS8); default the OpenSSH format.
    static func generateKey(type: String, bits: Int? = nil, passphrase: String = "", rounds: Int? = nil, cipher: String? = nil, format: String? = nil) throws -> (privateKey: String, publicKey: String, path: String) {
        try requireSSHKeygen()
        let dir = try tempDirectory()
        let path = dir.appendingPathComponent("key").path
        var args = ["-q", "-t", type, "-N", passphrase, "-C", "clack-test", "-f", path]
        if let bits { args += ["-b", "\(bits)"] }
        if let rounds { args += ["-a", "\(rounds)"] }
        if let cipher { args += ["-Z", cipher] }
        if let format { args += ["-m", format] }
        _ = try run("/usr/bin/ssh-keygen", args)
        return (try String(contentsOfFile: path, encoding: .utf8), try String(contentsOfFile: path + ".pub", encoding: .utf8), path)
    }

    /// `ssh-keygen -lf` on a public key line: returns the "SHA256:..." field.
    static func keygenFingerprint(ofPublicKeyLine line: String) throws -> String {
        let dir = try tempDirectory()
        let path = dir.appendingPathComponent("k.pub").path
        try (line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        let out = try run("/usr/bin/ssh-keygen", ["-lf", path])
        let fields = out.split(separator: " ")
        guard fields.count >= 2 else { throw NSError(domain: "Tools", code: 1, userInfo: [NSLocalizedDescriptionKey: "unexpected ssh-keygen output: \(out)"]) }
        return String(fields[1])
    }
}

// MARK: - Small concurrency helpers

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [T] = []
    func append(_ value: T) { lock.withLock { stored.append(value) } }
    var values: [T] { lock.withLock { stored } }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    let output: Data
    var description: String { "timed out waiting for \(what); output so far: \(String(decoding: output, as: UTF8.self).debugDescription)" }
}

/// Consumes a transport's events in the background and lets a test wait for conditions.
actor EventLog {
    private(set) var output = Data()
    private(set) var closes: [Error?] = []
    private(set) var finished = false
    private var waiters: [UUID: (condition: @Sendable (Data, Bool) -> Bool, what: String, continuation: CheckedContinuation<Void, Error>)] = [:]

    static func start(_ transport: SSHTransport) -> EventLog {
        let log = EventLog()
        let events = transport.events
        Task {
            for await event in events { await log.append(event) }
            await log.markFinished()
        }
        return log
    }

    private func append(_ event: TransportEvent) {
        switch event {
        case .output(let data): output.append(data)
        case .connectivity:
            break
        case .closed(let error): closes.append(error)
        }
        check()
    }

    private func markFinished() {
        finished = true
        check()
    }

    private func check() {
        for (id, waiter) in waiters where waiter.condition(output, finished) {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    private func expire(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: TimedOut(what: waiter.what, output: output))
    }

    func wait(for what: String, timeout: Double = 20, _ condition: @escaping @Sendable (Data, Bool) -> Bool) async throws {
        if condition(output, finished) { return }
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiters[id] = (condition, what, continuation)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.expire(id)
            }
        }
    }

    func waitForOutput(containing text: String, timeout: Double = 20) async throws {
        try await wait(for: text.debugDescription, timeout: timeout) { data, _ in
            String(decoding: data, as: UTF8.self).contains(text)
        }
    }

    func waitForFinish(timeout: Double = 20) async throws {
        try await wait(for: "the event stream to finish", timeout: timeout) { _, finished in finished }
    }

    var text: String { String(decoding: output, as: UTF8.self) }
}

/// Bounds an async operation so a hung handshake fails the test instead of hanging it.
func withTimeout<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimedOut(what: what, output: Data())
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

func acceptAnyHostKey() -> HostKeyValidator { { _, _ in true } }

/// Asserts `body` throws exactly `expected`.
func assertThrows(_ expected: TransportError, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected \(expected), nothing was thrown", file: file, line: line)
    } catch let error as TransportError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("expected \(expected), got \(error)", file: file, line: line)
    }
}
