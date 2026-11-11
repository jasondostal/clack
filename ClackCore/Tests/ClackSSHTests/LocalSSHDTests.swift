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

    /// A server whose only host key is RSA: signs in (rsa-sha2-512), and the trust check sees
    /// "ssh-rsa" with the fingerprint `ssh-keygen -lf` prints. Starts its own RSA-only sshd
    /// (tools/test-sshd with CLACK_TEST_SSHD_HOST_KEY_TYPE=rsa), so it always runs where
    /// /usr/sbin/sshd exists; CLACK_TEST_LOCAL_SSHD_RSA_ONLY_PORT is no longer needed.
    func testRSAOnlyHostKeyServerConnects() async throws {
        let sshd = try ScratchSSHD.start(hostKeyType: "rsa")
        defer { sshd.stop() }
        let hostKeyLine = try String(contentsOfFile: sshd.hostKeyPath, encoding: .utf8)
        XCTAssertTrue(hostKeyLine.hasPrefix("ssh-rsa "), hostKeyLine)
        let expected = try Tools.keygenFingerprint(ofPublicKeyLine: hostKeyLine.trimmingCharacters(in: .whitespacesAndNewlines))
        let seen = Box<HostKey>()
        let credential = Credential.privateKey(openSSH: try String(contentsOfFile: sshd.clientKeyPath, encoding: .utf8), passphrase: nil)
        let profile = sshd.profile()
        let result = try await withTimeout(30, "exec on the RSA-only sshd") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: { presented, _ in seen.append(presented); return true }, command: "echo rsa-host-ok")
        }
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "rsa-host-ok\n")
        XCTAssertEqual(seen.values, [HostKey(algorithm: "ssh-rsa", fingerprint: expected)])

        // Trusted once, the same key is recognised next time; a different one is a mismatch.
        let known = try XCTUnwrap(seen.values.first)
        let again = try await SSHCommand.run(host: profile, credential: credential, knownHostKey: known,
                                             validateHostKey: { presented, known in presented == known }, command: "true")
        XCTAssertEqual(again.exitStatus, 0)
        let other = HostKey(algorithm: "ssh-rsa", fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        await assertThrows(.hostKeyMismatch(expected: other.fingerprint, got: expected)) {
            _ = try await SSHCommand.run(host: profile, credential: credential, knownHostKey: other,
                                         validateHostKey: { presented, known in presented == known }, command: "true")
        }
    }

    /// keyboard-interactive against a real PAM stack. Needs CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT: a
    /// local sshd with UsePAM yes, KbdInteractiveAuthentication yes, PasswordAuthentication no,
    /// PubkeyAuthentication no (which needs root, so it is never part of the normal run). PAM
    /// asks "Password:", the password credential answers it once, PAM refuses the wrong
    /// password, and that reads as a rejected password, not "unsupported".
    func testKeyboardInteractiveOnlyServerFailsClearly() async throws {
        guard let port = ProcessInfo.processInfo.environment["CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT"].flatMap(Int.init) else {
            throw XCTSkip("set CLACK_TEST_LOCAL_SSHD_KBD_ONLY_PORT to run")
        }
        let profile = HostProfile(name: "kbd-only", hostname: "127.0.0.1", port: port, username: NSUserName(), auth: .password)
        await assertThrows(.authFailed("Permission denied: the server rejected the password for \(NSUserName()).")) {
            _ = try await withTimeout(20, "connect") {
                try await SSHCommand.run(
                    host: profile, credential: .password("unused"), knownHostKey: nil,
                    validateHostKey: acceptAnyHostKey(), command: "true"
                )
            }
        }
    }
}
