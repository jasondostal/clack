import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// Exec, env and keepalive against the real OpenSSH server named by env vars (see
/// `TestServer`). Skipped otherwise. Remote commands are harmless: printf, cat, kill $$, sleep.
final class SSHCommandIntegrationTests: XCTestCase {
    private func run(
        _ server: TestServer, _ command: String, stdin: Data? = nil, timeout: TimeInterval = 20,
        options: SSHOptions = SSHOptions(environment: [:])
    ) async throws -> SSHCommandResult {
        let credential = try server.credential()
        let profile = server.profile()
        return try await withTimeout(40, "exec") {
            try await SSHCommand.run(
                host: profile, credential: credential, knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                command: command, stdin: stdin, timeout: timeout, options: options
            )
        }
    }

    func testStdoutStderrAndExitStatusAreSeparateAndRaw() async throws {
        let server = try TestServer.fromEnvironment()
        let result = try await run(server, "printf 'a\\nb\\r\\n'; printf 'E\\n' >&2; exit 7")
        // No PTY: "\n" stays "\n" and stderr is its own stream.
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "a\nb\r\n")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "E\n")
        XCTAssertEqual(result.exitStatus, 7)
        XCTAssertNil(result.exitSignal)
    }

    func testRemoteAddressIsTheIPLiteralReached() async throws {
        let server = try TestServer.fromEnvironment()
        let result = try await run(server, "printf '%s' \"$SSH_CONNECTION\"")
        let address = try XCTUnwrap(result.remoteAddress)
        // SSH_CONNECTION = "client-ip client-port server-ip server-port", as sshd saw it.
        let fields = String(decoding: result.stdout, as: UTF8.self).split(separator: " ").map(String.init)
        XCTAssertEqual(fields.count, 4)
        XCTAssertEqual(address, fields[2], "the address we reached is the one sshd accepted on")
        XCTAssertEqual(result.remotePort, Int(fields[3]))
        var v4 = in_addr()
        var v6 = in6_addr()
        XCTAssertTrue(inet_pton(AF_INET, address, &v4) == 1 || inet_pton(AF_INET6, address, &v6) == 1, address)
    }

    func testStdinThenEOF() async throws {
        let server = try TestServer.fromEnvironment()
        let input = Data((0..<20_000).map { "row \($0)\n" }.joined().utf8)
        let result = try await run(server, "cat", stdin: input)
        XCTAssertEqual(result.stdout.count, input.count)
        XCTAssertTrue(result.stdout == input)
        XCTAssertEqual(result.exitStatus, 0)
    }

    func testKilledBySignal() async throws {
        let server = try TestServer.fromEnvironment()
        let result = try await run(server, "kill -TERM $$")
        XCTAssertNil(result.exitStatus)
        XCTAssertEqual(result.exitSignal, "TERM")
    }

    func testTimeout() async throws {
        let server = try TestServer.fromEnvironment()
        let started = Date()
        do {
            _ = try await run(server, "printf started; sleep 30", timeout: 1)
            XCTFail("should time out")
        } catch let timeout as SSHCommandTimedOut {
            XCTAssertEqual(String(decoding: timeout.partial.stdout, as: UTF8.self), "started")
        }
        // sshd holds a channel close until the command exits; we must not wait for that.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// Needs the server's AcceptEnv to include LC_* (Debian/Ubuntu default: `AcceptEnv LANG LC_*`).
    func testAcceptedEnvironmentIsSetAndRefusedIsHarmless() async throws {
        let server = try TestServer.fromEnvironment()
        let options = SSHOptions(environment: ["LC_CLACK_PROBE": "probe-ok", "CLACK_NOT_ACCEPTED": "x"])
        let result = try await run(server, "printf '%s|%s' \"$LC_CLACK_PROBE\" \"$CLACK_NOT_ACCEPTED\"", options: options)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "probe-ok|")
        XCTAssertEqual(result.exitStatus, 0)

        // Same through the PTY transport.
        let credential = try server.credential()
        let profile = server.profile(command: "printf '%s' \"$LC_CLACK_PROBE\"")
        let transport = try await withTimeout(30, "connect") {
            try await SSHTransport.connect(
                host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey(), options: options
            )
        }
        let log = EventLog.start(transport)
        try await log.waitForFinish()
        let text = await log.text
        XCTAssertEqual(text, "probe-ok")
    }

    /// OpenSSH must answer our probe: with one allowed miss and a 0.3 s interval, an
    /// unanswered probe would end this idle session within a second.
    func testOpenSSHAnswersKeepaliveProbes() async throws {
        let server = try TestServer.fromEnvironment()
        let credential = try server.credential()
        let profile = server.profile(command: "read line; printf 'still-%s' \"$line\"")
        let options = SSHOptions(keepaliveInterval: 0.3, keepaliveMaxMissed: 1, environment: [:])
        let transport = try await withTimeout(30, "connect") {
            try await SSHTransport.connect(
                host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey(), options: options
            )
        }
        let log = EventLog.start(transport)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let closesWhileIdle = await log.closes
        XCTAssertTrue(closesWhileIdle.isEmpty, "session ended while idle: \(closesWhileIdle)")
        try await transport.send(Data("up\r".utf8))
        try await log.waitForOutput(containing: "still-up")
        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertNil(closes.first ?? nil)
    }
}
