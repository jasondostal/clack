import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// Against a throwaway local OpenSSH sshd (see `LocalSSHD`). Skipped unless its env vars are set.
final class LocalSSHDTests: XCTestCase {
    /// A real OpenSSH server that goes silent (stopped, TCP still open) is detected by the
    /// keepalive and reported as connectionLost; TCP keepalive alone would take hours.
    func testFrozenOpenSSHIsConnectionLost() async throws {
        let sshd = try LocalSSHD.fromEnvironment()
        let before = Set(sshd.connectionProcesses())
        let credential = try sshd.credential()
        let profile = sshd.profile()
        let options = SSHOptions(keepaliveInterval: 0.5, keepaliveMaxMissed: 2, environment: [:])
        let transport = try await withTimeout(30, "connect") {
            try await SSHTransport.connect(
                host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey(), options: options
            )
        }
        let log = EventLog.start(transport)
        try await transport.send(Data("printf 'ready-%s\\n' ok\r".utf8))
        try await log.waitForOutput(containing: "ready-ok")

        // Probes are answered while the server runs: a few intervals pass without trouble.
        try await Task.sleep(nanoseconds: 1_600_000_000)
        let closesWhileUp = await log.closes
        XCTAssertTrue(closesWhileUp.isEmpty, "\(closesWhileUp)")

        let ours = sshd.connectionProcesses().filter { !before.contains($0) }
        XCTAssertFalse(ours.isEmpty, "found no per-connection sshd processes")
        defer { ours.forEach { kill($0, SIGKILL) } }
        ours.forEach { kill($0, SIGSTOP) }
        let frozenAt = Date()

        try await log.waitForFinish(timeout: 10)
        let elapsed = Date().timeIntervalSince(frozenAt)
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        guard case TransportError.connectionLost(let message)? = closes.first ?? nil else {
            return XCTFail("expected connectionLost, got \(String(describing: closes.first))")
        }
        XCTAssertTrue(message.contains("stopped responding"), message)
        XCTAssertLessThan(elapsed, 4, "2 missed at 0.5 s: declared on the third tick")
    }

    /// A server with only an RSA host key fails with a message naming what it offered.
    /// Needs CLACK_TEST_LOCAL_SSHD_RSA_ONLY_PORT: a second local sshd whose only HostKey is RSA.
    func testRSAOnlyHostKeyServerFailsClearly() async throws {
        guard let port = ProcessInfo.processInfo.environment["CLACK_TEST_LOCAL_SSHD_RSA_ONLY_PORT"].flatMap(Int.init) else {
            throw XCTSkip("set CLACK_TEST_LOCAL_SSHD_RSA_ONLY_PORT to run")
        }
        let profile = HostProfile(name: "rsa-only", hostname: "127.0.0.1", port: port, username: NSUserName(), auth: .password)
        let seen = Counter()
        do {
            _ = try await SSHCommand.run(
                host: profile, credential: .password("unused"), knownHostKey: nil,
                validateHostKey: { _, _ in seen.increment(); return true }, command: "true"
            )
            XCTFail("should not connect")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.hasPrefix("The server only offers rsa-sha2-512, rsa-sha2-256"), message)
            XCTAssertTrue(message.contains("RSA is not supported yet"), message)
        }
        XCTAssertEqual(seen.count, 0, "negotiation fails before any host key is presented")
    }

    /// keyboard-interactive is not implemented (swift-nio-ssh has no support for it), so a
    /// server offering only that must fail with an explanation, not hang or say "wrong password".
    /// Needs CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT: a local sshd with UsePAM yes,
    /// KbdInteractiveAuthentication yes, PasswordAuthentication no, PubkeyAuthentication no.
    func testKeyboardInteractiveOnlyServerFailsClearly() async throws {
        guard let port = ProcessInfo.processInfo.environment["CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT"].flatMap(Int.init) else {
            throw XCTSkip("set CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT to run")
        }
        let profile = HostProfile(name: "kbd-only", hostname: "127.0.0.1", port: port, username: NSUserName(), auth: .password)
        await assertThrows(.authFailed("The server does not accept password authentication (it accepts: nothing this client supports, e.g. keyboard-interactive only).")) {
            _ = try await withTimeout(20, "connect") {
                try await SSHCommand.run(
                    host: profile, credential: .password("unused"), knownHostKey: nil,
                    validateHostKey: acceptAnyHostKey(), command: "true"
                )
            }
        }
    }
}
