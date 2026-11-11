import Foundation
import SpliceTransport
import SwiftTerm
import XCTest
@testable import SpliceSSH

/// Against a real OpenSSH server named by env vars (see `TestServer`). Skipped otherwise.
/// Remote commands are deliberately harmless: printf, echo, stty, cat, read, exit.
final class SSHIntegrationTests: XCTestCase {
    private let size80x24 = TerminalSize(cols: 80, rows: 24)

    private func connect(
        _ server: TestServer,
        command: String? = nil,
        credential: Credential? = nil,
        size: TerminalSize? = nil,
        knownHostKey: HostKey? = nil,
        validator: HostKeyValidator? = nil,
        hooks: SSHTransport.ConnectHooks = .init()
    ) async throws -> SSHTransport {
        let credential = try credential ?? server.credential()
        let profile = server.profile(command: command)
        let size = size ?? size80x24
        let validator = validator ?? acceptAnyHostKey()
        return try await withTimeout(30, "connect") {
            try await SSHTransport.connect(
                host: profile, credential: credential, size: size,
                knownHostKey: knownHostKey, validateHostKey: validator, hooks: hooks
            )
        }
    }

    /// What `ssh-keyscan` + `ssh-keygen -lf` say the server's key of `algorithm` is.
    private func keyscanFingerprint(_ server: TestServer, algorithm: String) throws -> String {
        let scan = try Tools.run("/usr/bin/ssh-keyscan", ["-T", "10", "-p", "\(server.port)", server.host])
        let lines = scan.split(separator: "\n").filter { !$0.hasPrefix("#") }
        guard let line = lines.first(where: { $0.split(separator: " ").dropFirst().first.map(String.init) == algorithm }) else {
            throw NSError(domain: "keyscan", code: 1, userInfo: [NSLocalizedDescriptionKey: "ssh-keyscan returned no \(algorithm) key: \(scan)"])
        }
        // keyscan line: "host algorithm base64" → feed "algorithm base64" to ssh-keygen.
        return try Tools.keygenFingerprint(ofPublicKeyLine: line.split(separator: " ").dropFirst().joined(separator: " "))
    }

    // MARK: Host keys

    func testHostKeyFingerprintMatchesKeyscan() async throws {
        let server = try TestServer.fromEnvironment()
        let seen = Box<HostKey>()
        // Reject, so this test needs no credential at all.
        await assertThrows(.hostKeyRejected) {
            _ = try await self.connect(server, credential: .password("unused"), validator: { presented, _ in
                seen.append(presented)
                return false
            })
        }
        let presented = try XCTUnwrap(seen.values.first)
        XCTAssertEqual(seen.values.count, 1)
        XCTAssertTrue(presented.fingerprint.hasPrefix("SHA256:"))
        XCTAssertEqual(presented.fingerprint, try keyscanFingerprint(server, algorithm: presented.algorithm))
    }

    func testRejectedHostKeyAttemptsNoAuth() async throws {
        let server = try TestServer.fromEnvironment()
        let attempts = Counter()
        let calls = Counter()
        var hooks = SSHTransport.ConnectHooks()
        hooks.onAuthAttempt = { attempts.increment() }
        await assertThrows(.hostKeyRejected) {
            _ = try await self.connect(server, credential: .password("unused"), validator: { _, _ in
                calls.increment()
                return false
            }, hooks: hooks)
        }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(attempts.count, 0, "no credential may be offered to an untrusted server")

        // Positive control: the hook does fire when the key is accepted.
        let wrongKey = try Tools.generateKey(type: "ed25519")
        _ = try? await connect(server, credential: .privateKey(openSSH: wrongKey.privateKey, passphrase: nil), hooks: hooks)
        XCTAssertEqual(attempts.count, 1)
    }

    func testChangedHostKeyIsPassedToValidator() async throws {
        let server = try TestServer.fromEnvironment()
        let stale = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let seen = Box<(HostKey, HostKey?)>()
        let validator: HostKeyValidator = { presented, known in
            seen.append((presented, known))
            return false
        }
        do {
            _ = try await connect(server, credential: .password("unused"), knownHostKey: stale, validator: validator)
            XCTFail("should not connect")
        } catch TransportError.hostKeyMismatch(let expected, let got) {
            XCTAssertEqual(expected, stale.fingerprint)
            XCTAssertEqual(got, seen.values.first?.0.fingerprint)
        }
        XCTAssertEqual(seen.values.first?.1, stale, "the stored key reaches the validator untouched")
    }

    func testChangedHostKeyAcceptedByValidatorConnects() async throws {
        let server = try TestServer.fromEnvironment()
        let stale = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let transport = try await connect(server, command: "printf accepted", knownHostKey: stale)
        let log = EventLog.start(transport)
        try await log.waitForFinish()
        let text = await log.text
        XCTAssertEqual(text, "accepted")
    }

    // MARK: Auth

    func testKeyAuthLoginShell() async throws {
        let server = try TestServer.fromEnvironment()
        let transport = try await connect(server)
        let log = EventLog.start(transport)
        try await transport.send(Data("printf 'shell-%s\\n' ok; exit\r".utf8))
        try await log.waitForOutput(containing: "shell-ok\r\n")
        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        XCTAssertNil(closes.first ?? nil)
    }

    func testWrongKeyIsAuthFailed() async throws {
        let server = try TestServer.fromEnvironment()
        let wrongKey = try Tools.generateKey(type: "ed25519")
        do {
            _ = try await connect(server, credential: .privateKey(openSSH: wrongKey.privateKey, passphrase: nil))
            XCTFail("a key the server doesn't know must not authenticate")
        } catch TransportError.authFailed(let message) {
            XCTAssertTrue(message.contains("rejected the key"), message)
        }
    }

    // MARK: Output and lifecycle

    func testOutputOrderingAndCleanClose() async throws {
        let server = try TestServer.fromEnvironment()
        let command = "printf 'alpha\\nbeta\\n'; i=0; while [ $i -lt 3000 ]; do echo \"line $i\"; i=$((i+1)); done; printf END"
        let transport = try await connect(server, command: command)
        let log = EventLog.start(transport)
        try await log.waitForFinish(timeout: 30)

        // The PTY turns \n into \r\n (ONLCR); everything else must arrive verbatim, in order.
        var expected = "alpha\r\nbeta\r\n"
        for i in 0..<3000 { expected += "line \(i)\r\n" }
        expected += "END"
        let text = await log.text
        XCTAssertEqual(text.count, expected.count)
        XCTAssertTrue(text == expected, "output differs; first 200 chars: \(text.prefix(200).debugDescription)")

        let closes = await log.closes
        XCTAssertEqual(closes.count, 1, "exactly one .closed")
        XCTAssertNil(closes.first ?? nil, "clean remote exit closes with nil")
        XCTAssertEqual(transport.remoteExitStatus, 0)
    }

    func testPTYAdvertisesXterm256color() async throws {
        let server = try TestServer.fromEnvironment()
        let transport = try await connect(server, command: "printf '%s' \"$TERM\"; tput colors")
        let log = EventLog.start(transport)
        try await log.waitForFinish()
        let text = await log.text
        XCTAssertEqual(text, "xterm-256color256\r\n")
    }

    func testNonZeroExitIsStillACleanClose() async throws {
        let server = try TestServer.fromEnvironment()
        let transport = try await connect(server, command: "exit 3")
        let log = EventLog.start(transport)
        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        XCTAssertNil(closes.first ?? nil)
        XCTAssertEqual(transport.remoteExitStatus, 3)
    }

    func testResizeSendsWindowChange() async throws {
        let server = try TestServer.fromEnvironment()
        let transport = try await connect(server, command: "stty size; read line; stty size", size: size80x24)
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "24 80\r\n")

        try await transport.resize(TerminalSize(cols: 100, rows: 30))
        try await transport.send(Data("\r".utf8))
        try await log.waitForOutput(containing: "30 100\r\n")
        try await log.waitForFinish()
        let text = await log.text
        XCTAssertFalse(text.contains("24 80\r\n\r\n24 80"), "second stty must see the new size")
    }

    /// Proves bytes arrive unmangled by rendering them in a headless SwiftTerm terminal.
    func testRendersThroughHeadlessSwiftTerm() async throws {
        let server = try TestServer.fromEnvironment()
        // clear+home, red "RED" at (0,0), "plain" at (0,4), bold green ✓ (UTF-8 E2 9C 93) at (2,2), "xy" at (4,9).
        let script = "printf '\\033[2J\\033[H\\033[31mRED\\033[0m\\033[1;5Hplain\\033[3;3H\\033[1;32m\\342\\234\\223\\033[0m\\033[5;10Hxy'"
        let transport = try await connect(server, command: script)
        let log = EventLog.start(transport)
        try await log.waitForFinish()
        let bytes = await log.output

        let delegate = HeadlessDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24))
        terminal.feed(byteArray: [UInt8](bytes))

        func cell(_ row: Int, _ col: Int) throws -> CharData { try XCTUnwrap(terminal.getCharData(col: col, row: row)) }
        func text(_ row: Int, _ cols: Range<Int>) -> String {
            String(cols.compactMap { terminal.getCharacter(col: $0, row: row) })
        }

        XCTAssertEqual(text(0, 0..<3), "RED")
        for col in 0..<3 { XCTAssertEqual(try cell(0, col).attribute.fg, .ansi256(code: 1), "RED is red at col \(col)") }
        XCTAssertEqual(text(0, 4..<9), "plain")
        XCTAssertEqual(try cell(0, 4).attribute.fg, .defaultColor)
        XCTAssertEqual(terminal.getCharacter(col: 2, row: 2), "✓")
        XCTAssertEqual(try cell(2, 2).attribute.fg, .ansi256(code: 2))
        XCTAssertTrue(try cell(2, 2).attribute.style.contains(.bold))
        XCTAssertEqual(text(4, 9..<11), "xy")
    }

    func testSendAfterCloseThrowsAndCloseIsIdempotent() async throws {
        let server = try TestServer.fromEnvironment()
        let transport = try await connect(server, command: "cat")
        let log = EventLog.start(transport)
        try await transport.send(Data("hello-cat\r".utf8))
        // Echo from the tty plus cat's own copy: two lines.
        try await log.wait(for: "hello-cat twice") { data, _ in
            String(decoding: data, as: UTF8.self).components(separatedBy: "hello-cat\r\n").count >= 3
        }

        await transport.close()
        await transport.close()
        await assertThrows(.closed) { try await transport.send(Data("x".utf8)) }
        await assertThrows(.closed) { try await transport.resize(TerminalSize(cols: 10, rows: 10)) }

        try await log.waitForFinish()
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1, "exactly one .closed even after two close() calls")
        XCTAssertNil(closes.first ?? nil, "user close is a clean close")
    }
}

/// Minimal delegate for a display-less SwiftTerm `Terminal`.
final class HeadlessDelegate: TerminalDelegate {
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
