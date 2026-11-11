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
}
