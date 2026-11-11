import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// Jump hosts (ProxyJump) against real OpenSSH: throwaway sshds from tools/test-sshd on
/// this machine, one as the jump host and one (or two) behind it. Each has its own host
/// key and its own client key, so every hop signs in and is verified on its own.
final class JumpHostTests: XCTestCase {
    private func start(_ count: Int, extraConfig: [Int: String] = [:]) throws -> [ScratchSSHD] {
        var started: [ScratchSSHD] = []
        do {
            for index in 0..<count {
                started.append(try ScratchSSHD.start(extraConfig: extraConfig[index]))
            }
        } catch {
            started.forEach { $0.stop() }
            throw error
        }
        return started
    }

    private func connectJump(_ sshd: ScratchSSHD, name: String, via: SSHJumpHost? = nil,
                             options: SSHOptions = SSHOptions(environment: [:])) async throws -> SSHJumpHost {
        let credential = try sshd.credential()
        let host = sshd.host(name)
        var options = options
        options.jumpHost = via
        let chosen = options
        return try await withTimeout(30, "jump host \(name)") {
            try await SSHJumpHost.connect(host: host, credential: credential, knownHostKey: nil,
                                          validateHostKey: acceptAnyHostKey(), options: chosen)
        }
    }

    private func waitClosed(_ jump: SSHJumpHost, _ what: String) async throws {
        try await withTimeout(10, what) { await jump.waitUntilClosed() }
        XCTAssertFalse(jump.isOpen)
    }

    /// One hop: a command on the target runs over a direct-tcpip channel of the jump host,
    /// so the target sees the connection coming from the jump host, and the result has no
    /// peer address (the TCP connection is the jump host's). The jump connection stays up
    /// while the command's connection holds it and closes once nothing does.
    func testOneHopRunsACommandOnTheTargetThroughTheJumpHost() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (jumpServer, target) = (servers[0], servers[1])
        let jump = try await connectJump(jumpServer, name: "bastion")
        XCTAssertEqual(jump.name, "bastion")

        let credential = try target.credential()
        let profile = target.host("web")
        let result = try await withTimeout(30, "command through the jump host") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: acceptAnyHostKey(),
                                     command: "printf 'via-%s' \"$SSH_CONNECTION\"",
                                     options: SSHOptions(environment: [:], jumpHost: jump))
        }
        let text = String(decoding: result.stdout, as: UTF8.self)
        // client_ip client_port server_ip server_port: the target's sshd on its own port.
        let fields = text.dropFirst("via-".count).split(separator: " ")
        XCTAssertEqual(fields.count, 4, text)
        XCTAssertEqual(fields.last.map(String.init), String(target.port), text)
        XCTAssertNil(result.remoteAddress, "no peer address through a jump host")
        XCTAssertTrue(jump.isOpen, "the caller still holds it")

        jump.release()
        try await waitClosed(jump, "jump host closes when released")
    }

    /// A terminal session holds its jump host: released by the caller, it stays up until
    /// the session ends, then closes. The task-local route is taken when options name none.
    func testSessionHoldsItsJumpHostUntilItEnds() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let jump = try await connectJump(servers[0], name: "bastion")
        let credential = try servers[1].credential()
        let profile = servers[1].host("web")
        let transport = try await SSHJumpHost.$current.withValue(jump) {
            try await withTimeout(30, "session through the jump host") {
                try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                               knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                               options: SSHOptions(environment: [:]))
            }
        }
        XCTAssertNil(transport.remoteAddress)
        jump.release()
        let log = EventLog.start(transport)
        try await transport.send(Data("echo jumped-$((40+2))\r".utf8))
        try await log.waitForOutput(containing: "jumped-42")
        XCTAssertTrue(jump.isOpen, "the session holds it")

        await transport.close()
        try await waitClosed(jump, "jump host closes after the session")
    }

    /// Two hops: target behind b behind a. Every hop holds the one before it; closing the
    /// session closes the whole chain.
    func testTwoHopChain() async throws {
        let servers = try start(3)
        defer { servers.forEach { $0.stop() } }
        let outer = try await connectJump(servers[0], name: "outer")
        let inner = try await connectJump(servers[1], name: "inner", via: outer)
        outer.release()
        XCTAssertTrue(outer.isOpen, "the inner hop holds it")

        let credential = try servers[2].credential()
        let profile = servers[2].host("target")
        let transport = try await withTimeout(30, "session through two jump hosts") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:], jumpHost: inner))
        }
        inner.release()
        let log = EventLog.start(transport)
        try await transport.send(Data("echo two-hops-$((6*7))\r".utf8))
        try await log.waitForOutput(containing: "two-hops-42")

        await transport.close()
        try await waitClosed(inner, "inner hop closes after the session")
        try await waitClosed(outer, "outer hop closes after the inner one")
    }

    /// Each hop presents its own host key to its own check: the jump host's key to the
    /// jump host's validator, the target's to the target's. A rejected jump host key fails
    /// naming the jump host; a changed target key is the target's mismatch.
    func testEachHopVerifiesItsOwnHostKey() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (jumpServer, target) = (servers[0], servers[1])
        let jumpKey = try jumpServer.hostKey()
        let targetKey = try target.hostKey()
        XCTAssertNotEqual(jumpKey, targetKey)

        let seenByJump = Box<HostKey>()
        let jump = try await withTimeout(30, "jump host") {
            try await SSHJumpHost.connect(host: jumpServer.host("bastion"), credential: try jumpServer.credential(), knownHostKey: nil,
                                          validateHostKey: { key, _ in seenByJump.append(key); return true })
        }
        defer { jump.release() }
        XCTAssertEqual(seenByJump.values, [jumpKey])

        let seenByTarget = Box<HostKey>()
        let credential = try target.credential()
        _ = try await withTimeout(30, "target") {
            try await SSHCommand.run(host: target.host("web"), credential: credential, knownHostKey: nil,
                                     validateHostKey: { key, _ in seenByTarget.append(key); return true },
                                     command: "true", options: SSHOptions(environment: [:], jumpHost: jump))
        }
        XCTAssertEqual(seenByTarget.values, [targetKey])

        // The target's trusted key is a different one: the target's mismatch, as without a jump.
        let wrong = HostKey(algorithm: targetKey.algorithm, fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        await assertThrows(.hostKeyMismatch(expected: wrong.fingerprint, got: targetKey.fingerprint)) {
            _ = try await SSHCommand.run(host: target.host("web"), credential: credential, knownHostKey: wrong,
                                         validateHostKey: { presented, known in presented == known },
                                         command: "true", options: SSHOptions(environment: [:], jumpHost: jump))
        }

        // The jump host's own key turned down: the error names the jump host.
        do {
            let other = try await SSHJumpHost.connect(host: jumpServer.host("bastion"), credential: try jumpServer.credential(),
                                                      knownHostKey: nil, validateHostKey: { _, _ in false })
            other.release()
            XCTFail("connected with a rejected host key")
        } catch let error as SSHJumpError {
            XCTAssertEqual(error.hop, "bastion")
            XCTAssertEqual(error.error, .hostKeyRejected)
            XCTAssertTrue(error.description.hasPrefix("Jump host bastion ("), error.description)
        }
    }

    /// A key the jump host doesn't accept fails that hop, by name, as an auth failure
    /// (so the app can tell a wrong secret on a hop from one on the target).
    func testWrongCredentialOnAHopNamesTheHop() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        // The target's key is not in the jump host's authorized_keys.
        let wrongKey = try servers[1].credential()
        do {
            let jump = try await withTimeout(30, "jump host with the wrong key") {
                try await SSHJumpHost.connect(host: servers[0].host("bastion"), credential: wrongKey, knownHostKey: nil,
                                              validateHostKey: acceptAnyHostKey())
            }
            jump.release()
            XCTFail("signed in with a key the server doesn't accept")
        } catch let error as SSHJumpError {
            XCTAssertEqual(error.hop, "bastion")
            guard case .authFailed = error.error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.description.contains("bastion"), error.description)
            XCTAssertTrue(error.description.contains("sign-in failed"), error.description)
        }

        // A wrong key on the target behind a good jump host is the target's own failure.
        let jump = try await connectJump(servers[0], name: "bastion")
        defer { jump.release() }
        do {
            _ = try await SSHCommand.run(host: servers[1].host("web"), credential: try servers[0].credential(), knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "true",
                                         options: SSHOptions(environment: [:], jumpHost: jump))
            XCTFail("signed in to the target with the jump host's key")
        } catch TransportError.authFailed {
            // expected
        }
    }

    /// When the jump host drops, the session riding on it ends at once, and says the jump
    /// host was lost (by name) rather than "connection closed".
    func testJumpHostDropEndsTheSessionNamingIt() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let jump = try await connectJump(servers[0], name: "bastion")
        let credential = try servers[1].credential()
        let profile = servers[1].host("web")
        let transport = try await withTimeout(30, "session") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:], jumpHost: jump))
        }
        jump.release()
        let log = EventLog.start(transport)
        try await transport.send(Data("echo up-$((1+1))\r".utf8))
        try await log.waitForOutput(containing: "up-2")

        servers[0].dropConnections()
        try await log.waitForFinish(timeout: 10)
        let closes = await log.closes
        XCTAssertEqual(closes.count, 1)
        guard case TransportError.connectionLost(let message)? = closes.first ?? nil else {
            return XCTFail("expected connectionLost, got \(String(describing: closes.first))")
        }
        XCTAssertTrue(message.contains("jump host bastion"), message)
        try await waitClosed(jump, "jump connection gone")
    }

    /// In a chain, losing the outer hop reaches the session as the outer hop's loss.
    func testOuterHopDropInAChainNamesTheOuterHop() async throws {
        let servers = try start(3)
        defer { servers.forEach { $0.stop() } }
        let outer = try await connectJump(servers[0], name: "outer")
        let inner = try await connectJump(servers[1], name: "inner", via: outer)
        outer.release()
        let credential = try servers[2].credential()
        let profile = servers[2].host("target")
        let transport = try await withTimeout(30, "session") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:], jumpHost: inner))
        }
        inner.release()
        let log = EventLog.start(transport)
        try await transport.send(Data("echo up-$((1+1))\r".utf8))
        try await log.waitForOutput(containing: "up-2")

        servers[0].dropConnections()
        try await log.waitForFinish(timeout: 10)
        guard case TransportError.connectionLost(let message)? = (await log.closes.first) ?? nil else {
            return XCTFail("expected connectionLost")
        }
        XCTAssertTrue(message.contains("jump host outer"), message)
    }

    /// Nothing listening behind the jump host: the error says the jump host couldn't reach it.
    func testUnreachableTargetIsTheJumpHostsWords() async throws {
        let servers = try start(1)
        defer { servers.forEach { $0.stop() } }
        let jump = try await connectJump(servers[0], name: "bastion")
        defer { jump.release() }
        let closedPort = try Self.unusedPort()
        let target = HostProfile(name: "gone", hostname: "127.0.0.1", port: closedPort, username: NSUserName(), auth: .password)
        do {
            _ = try await SSHCommand.run(host: target, credential: try servers[0].credential(), knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "true",
                                         options: SSHOptions(environment: [:], jumpHost: jump))
            XCTFail("connected to a closed port")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("The jump host bastion could not reach 127.0.0.1:\(closedPort)"), message)
            XCTAssertTrue(message.contains("could not connect there"), message)
        }
        XCTAssertTrue(jump.isOpen, "a failed tunnel doesn't take the jump host down")
    }

    /// A jump host whose sshd turns forwarding off says so.
    func testJumpHostWithForwardingOffSaysSo() async throws {
        let servers = try start(2, extraConfig: [0: "AllowTcpForwarding no"])
        defer { servers.forEach { $0.stop() } }
        let jump = try await connectJump(servers[0], name: "bastion")
        defer { jump.release() }
        do {
            _ = try await SSHCommand.run(host: servers[1].host("web"), credential: try servers[1].credential(), knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "true",
                                         options: SSHOptions(environment: [:], jumpHost: jump))
            XCTFail("forwarded with AllowTcpForwarding no")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("bastion"), message)
            XCTAssertTrue(message.contains("AllowTcpForwarding"), message)
        }
    }

    /// A released jump host can't carry new connections.
    func testClosedJumpHostRefusesNewConnections() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let jump = try await connectJump(servers[0], name: "bastion")
        jump.release()
        try await waitClosed(jump, "released")
        do {
            _ = try await SSHCommand.run(host: servers[1].host("web"), credential: try servers[1].credential(), knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "true",
                                         options: SSHOptions(environment: [:], jumpHost: jump))
            XCTFail("used a closed jump host")
        } catch TransportError.connectionLost(let message) {
            XCTAssertTrue(message.contains("jump host bastion"), message)
        }
    }

    /// The jump host's keepalive notices a jump host that went silent (frozen, TCP still
    /// open), and the session riding on it ends naming it.
    func testFrozenJumpHostIsNoticedByItsKeepalive() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let before = Set(servers[0].connectionProcesses())
        let jump = try await connectJump(servers[0], name: "bastion",
                                         options: SSHOptions(keepaliveInterval: 0.5, keepaliveMaxMissed: 2, environment: [:]))
        let credential = try servers[1].credential()
        let profile = servers[1].host("web")
        let transport = try await withTimeout(30, "session") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(keepaliveInterval: nil, environment: [:], jumpHost: jump))
        }
        jump.release()
        let log = EventLog.start(transport)
        let frozen = servers[0].connectionProcesses().filter { !before.contains($0) }
        XCTAssertFalse(frozen.isEmpty)
        defer { frozen.forEach { kill($0, SIGKILL) } }
        frozen.forEach { kill($0, SIGSTOP) }
        try await log.waitForFinish(timeout: 10)
        guard case TransportError.connectionLost(let message)? = (await log.closes.first) ?? nil else {
            return XCTFail("expected connectionLost")
        }
        XCTAssertTrue(message.contains("jump host bastion"), message)
        XCTAssertTrue(message.contains("stopped responding"), message)
    }

    // MARK: Helpers

    static func unusedPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                guard Darwin.bind(fd, pointer, length) == 0 else { return -1 }
                return getsockname(fd, pointer, &length)
            }
        }
        guard bound == 0 else { throw NSError(domain: "unusedPort", code: Int(errno)) }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
