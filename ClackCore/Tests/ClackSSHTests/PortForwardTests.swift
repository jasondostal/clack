import Crypto
import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// Local (-L) and dynamic (-D, SOCKS5) forwards against real OpenSSH (a throwaway sshd
/// from tools/test-sshd), relaying to an echo server the test runs on 127.0.0.1.
final class PortForwardTests: XCTestCase {
    private func session(_ sshd: ScratchSSHD, forwards: [PortForward], jump: SSHJumpHost? = nil) async throws -> SSHTransport {
        let credential = try sshd.credential()
        let profile = sshd.host("forwarding")
        return try await withTimeout(30, "connect with forwards") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:], jumpHost: jump), forwards: forwards)
        }
    }

    private func waitFor(_ forwarder: SSHPortForwarder, _ what: String, timeout: Double = 10,
                         _ condition: @escaping @Sendable ([ForwardStatus]) -> Bool) async throws {
        try await withTimeout(timeout, what) {
            for await statuses in forwarder.updates() where condition(statuses) { return }
            throw TimedOut(what: what + " (updates ended)", output: Data())
        }
    }

    private static func random(_ count: Int, seed: UInt8 = 7) -> Data {
        var out = Data(capacity: count)
        var block = Array(SHA256.hash(data: Data([seed])))
        while out.count < count {
            out.append(contentsOf: block)
            block = Array(SHA256.hash(data: Data(block)))
        }
        return out.prefix(count)
    }

    /// Bytes go both ways, a half-close from the client reaches the destination (the
    /// echo server only answers EOF with EOF after writing everything back), and 8 MB
    /// arrive intact.
    func testLocalForwardRelaysBothWaysWithHalfCloseAndALargeTransfer() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let rule = PortForward(localPort: localPort, destinationHost: "127.0.0.1", destinationPort: echo.port, label: "echo")
        let transport = try await session(sshd, forwards: [rule])
        defer { Task { await transport.close() } }
        let forwarder = try XCTUnwrap(transport.forwarder)
        XCTAssertEqual(forwarder.statuses.map(\.state), [.listening])

        let small = Data("hello through the tunnel\n".utf8)
        let back = try await LoopbackSocket.exchange(port: localPort, data: small)
        XCTAssertEqual(back, small)

        let big = Self.random(8 * 1024 * 1024)
        let bigBack = try await LoopbackSocket.exchange(port: localPort, data: big, timeout: 120)
        XCTAssertEqual(bigBack.count, big.count)
        XCTAssertEqual(Data(SHA256.hash(data: bigBack)), Data(SHA256.hash(data: big)))

        try await waitFor(forwarder, "relays finished") { $0.first?.activeConnections == 0 && $0.first?.totalConnections == 2 }
        XCTAssertEqual(echo.connectionsAccepted, 2)
    }

    /// Many connections at once, each its own channel, all intact.
    func testManyConcurrentConnections() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                      destinationPort: echo.port)])
        defer { Task { await transport.close() } }
        let count = 32
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<count {
                group.addTask {
                    let payload = Self.random(64 * 1024 + index, seed: UInt8(index))
                    let back = try await LoopbackSocket.exchange(port: localPort, data: payload)
                    return back == payload
                }
            }
            var good = 0
            for try await ok in group where ok { good += 1 }
            XCTAssertEqual(good, count)
        }
        let forwarder = try XCTUnwrap(transport.forwarder)
        try await waitFor(forwarder, "all counted") { $0.first?.totalConnections == count && $0.first?.activeConnections == 0 }
    }

    /// A port already taken fails that rule alone, saying so; the other rule listens and
    /// the session works.
    func testPortInUseFailsOnlyThatRule() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let holder = try PortHolder()
        defer { holder.release() }
        let freePort = try JumpHostTests.unusedPort()
        let taken = PortForward(localPort: holder.port, destinationHost: "127.0.0.1", destinationPort: echo.port)
        let free = PortForward(localPort: freePort, destinationHost: "127.0.0.1", destinationPort: echo.port)
        let transport = try await session(sshd, forwards: [taken, free])
        defer { Task { await transport.close() } }
        let statuses = try XCTUnwrap(transport.forwarder).statuses
        guard case .failed(let reason) = statuses[0].state else { return XCTFail("\(statuses[0])") }
        XCTAssertTrue(reason.contains("already in use"), reason)
        XCTAssertEqual(statuses[1].state, .listening)

        let log = EventLog.start(transport)
        try await transport.send(Data("echo still-$((2+3))\r".utf8))
        try await log.waitForOutput(containing: "still-5")
        let back = try await LoopbackSocket.exchange(port: freePort, data: Data("ok".utf8))
        XCTAssertEqual(back, Data("ok".utf8))
    }

    /// A server with forwarding off: the listener is up (we can't know before a
    /// connection), each connection is closed, and the rule says why.
    func testServerRefusingForwardingIsAReadablePerRuleError() async throws {
        let sshd = try ScratchSSHD.start(extraConfig: "AllowTcpForwarding no")
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                      destinationPort: echo.port)])
        defer { Task { await transport.close() } }
        let forwarder = try XCTUnwrap(transport.forwarder)
        let back = try await LoopbackSocket.exchange(port: localPort, data: Data("x".utf8))
        XCTAssertEqual(back, Data(), "closed without relaying")
        try await waitFor(forwarder, "the refusal recorded") { $0.first?.lastError != nil }
        let status = forwarder.statuses[0]
        XCTAssertEqual(status.state, .listening)
        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("AllowTcpForwarding"), message)
        XCTAssertTrue(message.contains("127.0.0.1:\(echo.port)"), message)
        XCTAssertEqual(echo.connectionsAccepted, 0)
    }

    /// A destination that refuses: the rule records it, and keeps listening.
    func testDestinationRefusingIsRecorded() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let closedPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                      destinationPort: closedPort)])
        defer { Task { await transport.close() } }
        let forwarder = try XCTUnwrap(transport.forwarder)
        _ = try await LoopbackSocket.exchange(port: localPort, data: Data("x".utf8))
        try await waitFor(forwarder, "the failure recorded") { $0.first?.lastError != nil }
        let message = try XCTUnwrap(forwarder.statuses[0].lastError)
        XCTAssertTrue(message.contains("could not connect there"), message)
        XCTAssertEqual(forwarder.statuses[0].state, .listening)
    }

    /// Forwards end with the session: listeners closed, state stopped, updates finish.
    func testForwardsStopWhenTheSessionEnds() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                      destinationPort: echo.port)])
        let forwarder = try XCTUnwrap(transport.forwarder)
        await transport.close()
        try await waitFor(forwarder, "stopped") { $0.first?.state == .stopped }
        XCTAssertThrowsError(try LoopbackSocket.connect(port: localPort))
        let ended = Box<Int>()
        try await withTimeout(5, "updates finish") {
            for await _ in forwarder.updates() { ended.append(1) }
        }
        XCTAssertEqual(ended.values.count, 1, "the final state, then the end")
    }

    /// After the app comes back (simulated: the listener closed under us), refresh
    /// listens again and connections are relayed as before.
    func testRefreshListensAgain() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let localPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                      destinationPort: echo.port)])
        defer { Task { await transport.close() } }
        let forwarder = try XCTUnwrap(transport.forwarder)
        await forwarder.refresh(rebindAll: true)
        XCTAssertEqual(forwarder.statuses.first?.state, .listening)
        let back = try await LoopbackSocket.exchange(port: localPort, data: Data("again".utf8))
        XCTAssertEqual(back, Data("again".utf8))
    }

    /// SOCKS5: the client names the destination (IPv4 literal, then a domain name), the
    /// proxy connects it through the server.
    func testDynamicForwardIsASOCKS5Proxy() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let socksPort = try JumpHostTests.unusedPort()
        let transport = try await session(sshd, forwards: [PortForward(kind: .dynamic, localPort: socksPort)])
        defer { Task { await transport.close() } }
        XCTAssertEqual(transport.forwarder?.statuses.first?.state, .listening)

        let v4: [UInt8] = [5, 1, 0, 1, 127, 0, 0, 1, UInt8(echo.port >> 8), UInt8(echo.port & 0xFF)]
        let byName: [UInt8] = [5, 1, 0, 3, 9] + Array("localhost".utf8) + [UInt8(echo.port >> 8), UInt8(echo.port & 0xFF)]
        for request in [v4, byName] {
            let fd = try LoopbackSocket.connect(port: socksPort)
            defer { close(fd) }
            var tv = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            try LoopbackSocket.writeAll(fd, Data([5, 1, 0]))
            XCTAssertEqual(LoopbackSocket.readExactly(fd, 2), Data([5, 0]))
            // The request and the first data in one write, as some clients do.
            try LoopbackSocket.writeAll(fd, Data(request) + Data("socks!".utf8))
            let reply = LoopbackSocket.readExactly(fd, 10)
            XCTAssertEqual(reply.prefix(2), Data([5, 0]), "\(Array(reply))")
            XCTAssertEqual(LoopbackSocket.readExactly(fd, 6), Data("socks!".utf8))
            shutdown(fd, SHUT_WR)
            XCTAssertEqual(LoopbackSocket.readAll(fd), Data())
        }

        // A closed destination gets a refusal reply, not a hang.
        let closedPort = try JumpHostTests.unusedPort()
        let fd = try LoopbackSocket.connect(port: socksPort)
        defer { close(fd) }
        var tv = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        try LoopbackSocket.writeAll(fd, Data([5, 1, 0, 5, 1, 0, 1, 127, 0, 0, 1, UInt8(closedPort >> 8), UInt8(closedPort & 0xFF)]))
        let refused = LoopbackSocket.readAll(fd)
        XCTAssertEqual(Array(refused.prefix(2)), [5, 0])
        XCTAssertEqual(refused.count, 12)
        XCTAssertEqual(refused[refused.startIndex + 3], SOCKS5.Reply.connectionRefused.rawValue)
    }

    /// Forwards over a session that itself runs through a jump host.
    func testLocalForwardOverAJumpedSession() async throws {
        let jumpServer = try ScratchSSHD.start()
        defer { jumpServer.stop() }
        let target = try ScratchSSHD.start()
        defer { target.stop() }
        let echo = try EchoServer()
        defer { echo.stop() }
        let jump = try await withTimeout(30, "jump") {
            try await SSHJumpHost.connect(host: jumpServer.host("bastion"), credential: try jumpServer.credential(),
                                          knownHostKey: nil, validateHostKey: acceptAnyHostKey())
        }
        let localPort = try JumpHostTests.unusedPort()
        let transport = try await session(target, forwards: [PortForward(localPort: localPort, destinationHost: "127.0.0.1",
                                                                        destinationPort: echo.port)], jump: jump)
        jump.release()
        defer { Task { await transport.close() } }
        let payload = Self.random(512 * 1024)
        let back = try await LoopbackSocket.exchange(port: localPort, data: payload)
        XCTAssertEqual(back, payload)
    }
}

/// SOCKS5 message parsing, byte by byte from RFC 1928.
final class SOCKS5ParsingTests: XCTestCase {
    func testGreeting() {
        XCTAssertEqual(SOCKS5.parseGreeting([]), .needMore)
        XCTAssertEqual(SOCKS5.parseGreeting([5]), .needMore)
        XCTAssertEqual(SOCKS5.parseGreeting([5, 2, 0]), .needMore)
        XCTAssertEqual(SOCKS5.parseGreeting([5, 2, 0, 2, 9]), .done([0, 2], consumed: 4))
        guard case .invalid = SOCKS5.parseGreeting([4, 1, 0]) else { return XCTFail("SOCKS4 accepted") }
        guard case .invalid = SOCKS5.parseGreeting([5, 0]) else { return XCTFail("no methods accepted") }
    }

    func testMethodReplyPicksNoAuthenticationOrNone() {
        XCTAssertEqual(SOCKS5.methodReply(for: [2, 0]), [5, 0])
        XCTAssertEqual(SOCKS5.methodReply(for: [2]), [5, 0xFF])
    }

    func testRequestIPv4() {
        XCTAssertEqual(SOCKS5.parseRequest([5, 1, 0, 1, 10, 0, 0, 7, 0x1F, 0x90, 0xAA]),
                       .done(.init(command: 1, host: "10.0.0.7", port: 8080), consumed: 10))
        XCTAssertEqual(SOCKS5.parseRequest([5, 1, 0, 1, 10, 0, 0, 7, 0x1F]), .needMore)
    }

    func testRequestDomain() {
        let name = Array("example.net".utf8)
        XCTAssertEqual(SOCKS5.parseRequest([5, 1, 0, 3, UInt8(name.count)] + name + [0, 80]),
                       .done(.init(command: 1, host: "example.net", port: 80), consumed: 5 + name.count + 2))
        XCTAssertEqual(SOCKS5.parseRequest([5, 1, 0, 3, UInt8(name.count)] + name), .needMore)
        guard case .invalid = SOCKS5.parseRequest([5, 1, 0, 3, 0, 0, 80]) else { return XCTFail("empty name") }
        guard case .invalid = SOCKS5.parseRequest([5, 1, 0, 3, 3, 0x61, 0, 0x62, 0, 80]) else { return XCTFail("NUL in name") }
    }

    func testRequestIPv6() {
        var bytes: [UInt8] = [5, 1, 0, 4]
        bytes += [0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [1]
        bytes += [0x01, 0xBB]
        XCTAssertEqual(SOCKS5.parseRequest(bytes), .done(.init(command: 1, host: "2001:db8::1", port: 443), consumed: 22))
        XCTAssertEqual(SOCKS5.parseRequest(Array(bytes.prefix(21))), .needMore)
    }

    func testRequestOtherCommandsParseAndUnknownAddressTypesDont() {
        // BIND (2) parses; the handler answers "command not supported".
        XCTAssertEqual(SOCKS5.parseRequest([5, 2, 0, 1, 1, 2, 3, 4, 0, 1]),
                       .done(.init(command: 2, host: "1.2.3.4", port: 1), consumed: 10))
        guard case .invalid = SOCKS5.parseRequest([5, 1, 0, 9, 0, 0]) else { return XCTFail("address type 9") }
        guard case .invalid = SOCKS5.parseRequest([4, 1, 0, 1, 1, 2, 3, 4, 0, 1]) else { return XCTFail("version 4") }
    }

    func testReplyBytes() {
        XCTAssertEqual(SOCKS5.reply(.succeeded), [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(SOCKS5.reply(.commandNotSupported)[1], 7)
    }

    func testChannelRefusalsMapToReplies() {
        XCTAssertEqual(ChannelOpenRefusal(code: 1, text: "open failed").explanation.contains("AllowTcpForwarding"), true)
        XCTAssertEqual(ChannelOpenRefusal(code: 2, text: "Connection refused").explanation,
                       "the server could not connect there (Connection refused)")
    }
}

/// Rules that can't work are refused before anything is bound.
final class PortForwardRuleTests: XCTestCase {
    func testUnusableRules() {
        XCTAssertTrue(PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80).isUsable)
        XCTAssertTrue(PortForward(kind: .dynamic, localPort: 1080).isUsable)
        XCTAssertFalse(PortForward(localPort: 0, destinationHost: "localhost", destinationPort: 80).isUsable)
        XCTAssertFalse(PortForward(localPort: 70000, destinationHost: "localhost", destinationPort: 80).isUsable)
        XCTAssertFalse(PortForward(localPort: 8080, destinationHost: " ", destinationPort: 80).isUsable)
        XCTAssertFalse(PortForward(localPort: 8080, destinationHost: "db", destinationPort: 0).isUsable)
    }

    func testSummary() {
        XCTAssertEqual(PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80).summary, "8080 \u{2192} localhost:80")
        XCTAssertEqual(PortForward(localPort: 8080, destinationHost: "::1", destinationPort: 80).summary, "8080 \u{2192} [::1]:80")
        XCTAssertEqual(PortForward(kind: .dynamic, localPort: 1080).summary, "1080 \u{2192} SOCKS proxy")
    }
}
