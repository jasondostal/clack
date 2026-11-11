import Foundation
import ClackTransport
import NIOSSH
import XCTest
@testable import ClackSSH

/// Exec, keepalive, env and password auth against `InProcessSSHServer`. Always run.
final class InProcessServerTests: XCTestCase {
    private var server: InProcessSSHServer!

    override func setUp() async throws {
        server = try await InProcessSSHServer.start()
    }

    override func tearDown() async throws {
        await server.stop()
    }

    private var profile: HostProfile {
        HostProfile(name: "local", hostname: "127.0.0.1", port: server.port, username: server.username, auth: .password)
    }

    private var password: Credential { .password(server.password) }

    private func run(_ command: String, stdin: Data? = nil, timeout: TimeInterval = 10, options: SSHOptions = .init(environment: [:])) async throws -> SSHCommandResult {
        let profile = self.profile
        let password = self.password
        return try await withTimeout(20, "exec \(command)") {
            try await SSHCommand.run(
                host: profile, credential: password, knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                command: command, stdin: stdin, timeout: timeout, options: options
            )
        }
    }

    private func shell(options: SSHOptions, credential: Credential? = nil) async throws -> SSHTransport {
        let profile = self.profile
        let credential = credential ?? password
        return try await withTimeout(20, "connect") {
            try await SSHTransport.connect(
                host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey(), options: options
            )
        }
    }

    // MARK: Exec

    func testExecSeparatesStdoutStderrAndExitStatus() async throws {
        let result = try await run("split")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "out\n")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "err\n")
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertNil(result.exitSignal)
    }

    func testExecBytesArriveUnmangled() async throws {
        let result = try await run("binary")
        XCTAssertEqual([UInt8](result.stdout), Array(0...255))
        XCTAssertEqual(result.exitStatus, 0)
    }

    func testExecStdinIsDeliveredThenEOF() async throws {
        let input = Data("line one\nline two\r\n\u{0}tail".utf8)
        let result = try await run("cat", stdin: input)
        XCTAssertEqual(result.stdout, input)
        XCTAssertEqual(result.exitStatus, 0, "cat only exits once it sees our EOF")
    }

    func testExecReportsTheAddressItReached() async throws {
        let result = try await run("split")
        XCTAssertEqual(result.remoteAddress, "127.0.0.1")
        XCTAssertEqual(result.remotePort, server.port)
    }

    func testExecExitSignal() async throws {
        let result = try await run("signal")
        XCTAssertNil(result.exitStatus)
        XCTAssertEqual(result.exitSignal, "TERM")
    }

    func testExecTimeoutCarriesPartialOutput() async throws {
        let started = Date()
        do {
            _ = try await run("hang", timeout: 0.5)
            XCTFail("should time out")
        } catch let timeout as SSHCommandTimedOut {
            XCTAssertEqual(String(decoding: timeout.partial.stdout, as: UTF8.self), "started\n")
            XCTAssertEqual(timeout.seconds, 0.5)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testExecLostConnectionIsConnectionLost() async throws {
        let server = self.server!
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            await server.stop()
        }
        do {
            _ = try await run("hang", timeout: 10)
            XCTFail("should fail")
        } catch TransportError.connectionLost {
            // expected
        }
    }

    func testExecWrongPasswordIsAuthFailed() async throws {
        let profile = self.profile
        await assertThrows(.authFailed("Permission denied: the server rejected the password for tester.")) {
            _ = try await SSHCommand.run(
                host: profile, credential: .password("wrong"), knownHostKey: nil,
                validateHostKey: acceptAnyHostKey(), command: "split"
            )
        }
    }

    // MARK: Environment

    func testEnvironmentRequestsReachTheServer() async throws {
        let options = SSHOptions(environment: ["LANG": "C.UTF-8", "LC_CTYPE": "UTF-8"])
        let result = try await run("env", options: options)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "LANG=C.UTF-8\nLC_CTYPE=UTF-8\n")
    }

    func testEmptyEnvironmentSendsNothing() async throws {
        let result = try await run("env", options: SSHOptions(environment: [:]))
        XCTAssertEqual(result.stdout, Data())
    }

    // MARK: Auth

    func testPasswordLoginShell() async throws {
        let transport = try await shell(options: SSHOptions(keepaliveInterval: nil, environment: [:]))
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "fake-shell$ ")
        try await transport.send(Data("exit\r".utf8))
        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        XCTAssertNil(closes.first ?? nil)
        XCTAssertEqual(transport.remoteAddress, "127.0.0.1")
    }

    /// Our own key decryption, end to end: the server only accepts a valid signature.
    func testEncryptedECDSAKeyLogsIn() async throws {
        await server.stop()
        let key = try Tools.generateKey(type: "ecdsa", bits: 384, passphrase: "pp", rounds: 4)
        server = try await InProcessSSHServer.start(authorizedKey: try NIOSSHPublicKey(openSSHPublicKey: key.publicKey.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").prefix(2).joined(separator: " ")))
        let result = try await run("split", options: SSHOptions(environment: [:]))
        XCTAssertEqual(result.exitStatus, 3, "password still works")
        let profile = self.profile
        let keyed = try await SSHCommand.run(
            host: profile, credential: .privateKey(openSSH: key.privateKey, passphrase: "pp"),
            knownHostKey: nil, validateHostKey: acceptAnyHostKey(), command: "split"
        )
        XCTAssertEqual(keyed.exitStatus, 3)

        let other = try Tools.generateKey(type: "ed25519")
        do {
            _ = try await SSHCommand.run(
                host: profile, credential: .privateKey(openSSH: other.privateKey, passphrase: nil),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey(), command: "split"
            )
            XCTFail("an unauthorized key must not log in")
        } catch TransportError.authFailed(let message) {
            XCTAssertTrue(message.contains("rejected the key"), message)
        }
    }

    // MARK: Keepalive

    func testKeepaliveProbesAreAnsweredAndTheSessionStaysUp() async throws {
        let transport = try await shell(options: SSHOptions(keepaliveInterval: 0.2, keepaliveMaxMissed: 1, environment: [:]))
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "fake-shell$ ")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertGreaterThanOrEqual(server.keepaliveProbes, 4, "a probe every 0.2 s")
        let closesWhileIdle = await log.closes
        XCTAssertTrue(closesWhileIdle.isEmpty, "answered probes must not end the session: \(closesWhileIdle)")
        try await transport.send(Data("exit\r".utf8))
        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertNil(closes.first ?? nil)
    }

    func testSilentServerIsConnectionLost() async throws {
        let transport = try await shell(options: SSHOptions(keepaliveInterval: 0.2, keepaliveMaxMissed: 3, environment: [:]))
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "fake-shell$ ")
        try await server.freeze()
        let frozenAt = Date()
        try await log.waitForFinish(timeout: 10)
        let elapsed = Date().timeIntervalSince(frozenAt)
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        guard case TransportError.connectionLost(let message)? = closes.first ?? nil else {
            return XCTFail("expected connectionLost, got \(String(describing: closes.first))")
        }
        XCTAssertTrue(message.contains("stopped responding"), message)
        // 3 unanswered probes, declared on the 4th tick: about 0.8 s.
        XCTAssertGreaterThan(elapsed, 0.5)
        XCTAssertLessThan(elapsed, 3)
        await assertThrows(.closed) { try await transport.send(Data("x".utf8)) }
    }

    func testKeepaliveOffSendsNoProbes() async throws {
        let transport = try await shell(options: SSHOptions(keepaliveInterval: nil, environment: [:]))
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "fake-shell$ ")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(server.keepaliveProbes, 0)
        await transport.close()
    }

    func testDefaultOptions() {
        let options = SSHOptions.default
        XCTAssertEqual(options.keepaliveInterval, 30)
        XCTAssertEqual(options.keepaliveMaxMissed, 3)
        XCTAssertEqual(options.environment, SSHOptions.localeEnvironment())
    }
}
