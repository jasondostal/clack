import ClackTransport
import XCTest
@testable import Clack

final class HostStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testRoundTripThroughDisk() throws {
        let keyID = UUID()
        let a = HostProfile(name: "a", hostname: "a.example.net", username: "alice", auth: .password)
        let b = HostProfile(name: "b", hostname: "b.example.net", port: 2222, username: "bob",
                            auth: .key(id: keyID), startupCommand: "tmux new -A -s main")

        let store = HostStore(directory: directory)
        XCTAssertEqual(store.hosts, [])
        try store.save(a)
        try store.save(b)

        let reloaded = HostStore(directory: directory)
        XCTAssertEqual(reloaded.hosts, [a, b])
        XCTAssertEqual(reloaded.host(matching: "B.EXAMPLE.NET"), b)
        XCTAssertEqual(reloaded.host(matching: "a"), a)
    }

    @MainActor
    func testRexProfilesPreserveOrderAndLegacyHostList() throws {
        enum LegacyCarrier: String, Decodable { case ssh, mosh }
        struct LegacyHost: Decodable { let id: UUID; let carrier: LegacyCarrier }
        struct LegacyStore: Decodable { let hosts: [LegacyHost] }

        let store = HostStore(directory: directory)
        let profiles = [Carrier.rex, .ssh, .rex, .mosh, .rex].enumerated().map { i, carrier in
            HostProfile(name: "Host \(i)", hostname: "example.net", username: "alex",
                        auth: .password, carrier: carrier)
        }
        for profile in profiles { try store.save(profile) }
        let bytes = try Data(contentsOf: directory.appendingPathComponent("hosts.json"))
        let legacy = try JSONDecoder().decode(LegacyStore.self, from: bytes)
        XCTAssertEqual(legacy.hosts.map(\.id), [profiles[1].id, profiles[3].id])
        XCTAssertEqual(legacy.hosts.map(\.carrier), [.ssh, .mosh])
        XCTAssertEqual(HostStore(directory: directory).hosts, profiles)
    }

    @MainActor
    func testEditReplacesAndDeleteRemoves() throws {
        let store = HostStore(directory: directory)
        var host = HostProfile(name: "a", hostname: "a.example.net", username: "alice", auth: .password)
        try store.save(host)
        host.port = 2200
        host.startupCommand = nil
        try store.save(host)
        XCTAssertEqual(HostStore(directory: directory).hosts, [host])

        try store.delete(id: host.id)
        XCTAssertEqual(HostStore(directory: directory).hosts, [])
    }

    @MainActor
    func testJSONHasNoSecrets() throws {
        let store = HostStore(directory: directory)
        try store.save(HostProfile(name: "a", hostname: "a.example.net", username: "alice", auth: .key(id: UUID())))
        let json = try String(contentsOf: directory.appendingPathComponent("hosts.json"), encoding: .utf8)
        XCTAssertFalse(json.lowercased().contains("password\""))
        XCTAssertFalse(json.contains("PRIVATE KEY"))
    }
}

final class KnownHostsTests: XCTestCase {
    private let key = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaaa")
    private let other = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:bbbb")

    func testDecisions() {
        XCTAssertEqual(HostKeyDecision.decide(presented: key, known: nil), .unknown)
        XCTAssertEqual(HostKeyDecision.decide(presented: key, known: key), .trusted)
        XCTAssertEqual(HostKeyDecision.decide(presented: other, known: key), .changed(previous: key))
        // Same fingerprint under a different algorithm is still a change.
        let rsa = HostKey(algorithm: "rsa-sha2-512", fingerprint: key.fingerprint)
        XCTAssertEqual(HostKeyDecision.decide(presented: rsa, known: key), .changed(previous: key))
    }

    func testStorePersistsPerHostAndPort() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = KnownHostsStore(directory: directory)
        XCTAssertEqual(store.decision(presented: key, hostname: "h.example.net", port: 22), .unknown)
        try store.trust(key, hostname: "h.example.net", port: 22)

        let reloaded = KnownHostsStore(directory: directory)
        XCTAssertEqual(reloaded.decision(presented: key, hostname: "H.example.net", port: 22), .trusted)
        XCTAssertEqual(reloaded.decision(presented: other, hostname: "h.example.net", port: 22), .changed(previous: key))
        // A different port is a different entry.
        XCTAssertEqual(reloaded.decision(presented: key, hostname: "h.example.net", port: 2222), .unknown)
        XCTAssertEqual(KnownHostsStore.entryName(hostname: "h", port: 2222), "[h]:2222")
    }

    func testTrustFlowAsksOnlyWhenNeededAndRemembersOnYes() async {
        var asked: [HostKeyRequest] = []
        var remembered: [HostKey] = []

        // Same key: no question.
        var ok = await HostKeyTrust.validate(presented: key, known: key, endpoint: "h",
                                             ask: { asked.append($0); return false }, remember: { remembered.append($0) })
        XCTAssertTrue(ok)
        XCTAssertTrue(asked.isEmpty)

        // New host, user declines: not remembered.
        ok = await HostKeyTrust.validate(presented: key, known: nil, endpoint: "h",
                                         ask: { asked.append($0); return false }, remember: { remembered.append($0) })
        XCTAssertFalse(ok)
        XCTAssertEqual(asked.last?.isChange, false)
        XCTAssertTrue(remembered.isEmpty)

        // Changed key, user accepts: the warning carries both keys, new one remembered.
        ok = await HostKeyTrust.validate(presented: other, known: key, endpoint: "h",
                                         ask: { asked.append($0); return true }, remember: { remembered.append($0) })
        XCTAssertTrue(ok)
        XCTAssertEqual(asked.last?.previous, key)
        XCTAssertEqual(asked.last?.presented, other)
        XCTAssertEqual(remembered, [other])
    }
}

final class KeyMappingTests: XCTestCase {
    func testControlLetters() {
        XCTAssertEqual(KeyMapping.control("c"), [0x03])
        XCTAssertEqual(KeyMapping.control("C"), [0x03])
        XCTAssertEqual(KeyMapping.control("a"), [0x01])
        XCTAssertEqual(KeyMapping.control("d"), [0x04])
        XCTAssertEqual(KeyMapping.control("z"), [0x1a])
        XCTAssertEqual(KeyMapping.control("l"), [0x0c])
    }

    func testControlSymbols() {
        XCTAssertEqual(KeyMapping.control("["), [0x1b])
        XCTAssertEqual(KeyMapping.control("\\"), [0x1c])
        XCTAssertEqual(KeyMapping.control("]"), [0x1d])
        XCTAssertEqual(KeyMapping.control("^"), [0x1e])
        XCTAssertEqual(KeyMapping.control("_"), [0x1f])
        XCTAssertEqual(KeyMapping.control("/"), [0x1f])
        XCTAssertEqual(KeyMapping.control("@"), [0x00])
        XCTAssertEqual(KeyMapping.control(" "), [0x00])
        XCTAssertEqual(KeyMapping.control("?"), [0x7f])
    }

    func testNoControlForm() {
        XCTAssertNil(KeyMapping.control("|"))
        XCTAssertNil(KeyMapping.control("~"))
        XCTAssertNil(KeyMapping.control("é"))
        XCTAssertNil(KeyMapping.control("ab"))
        XCTAssertNil(KeyMapping.control(""))
    }

    func testPlainKeys() {
        XCTAssertEqual(KeyMapping.escape, [0x1b])
        XCTAssertEqual(KeyMapping.tab, [0x09])
        for symbol in ["|", "/", "~", "-"] {
            XCTAssertTrue(KeyMapping.symbols.contains(symbol), symbol)
        }
    }
}

final class DemoTransportTests: XCTestCase {
    private func collect(_ transport: DemoTransport) async -> [TransportEvent] {
        var events: [TransportEvent] = []
        for await event in transport.events { events.append(event) }
        return events
    }

    private func outputText(_ events: [TransportEvent]) -> String {
        events.compactMap { event -> Data? in
            if case .output(let data) = event { return data }
            return nil
        }.reduce(into: Data()) { $0.append($1) }
        .withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }

    private func closedCount(_ events: [TransportEvent]) -> Int {
        events.filter { if case .closed = $0 { return true } else { return false } }.count
    }

    func testOrderedOutputAndOneClosedAtTheEnd() async throws {
        let transport = DemoTransport(size: TerminalSize(cols: 50, rows: 20))
        for ch in "echo" { try await transport.send(Data(String(ch).utf8)) }
        try await transport.send(Data([0x03]))       // ctrl-C shows as ^C
        try await transport.send(Data("size\r".utf8))
        try await transport.resize(TerminalSize(cols: 60, rows: 24))
        try await transport.send(Data("size\r".utf8))
        try await transport.send(Data("exit\r".utf8))

        let events = await collect(transport)
        XCTAssertEqual(closedCount(events), 1)
        guard case .closed(let error)? = events.last else { return XCTFail("last event must be .closed") }
        XCTAssertNil(error)

        let text = outputText(events)
        let echo = try XCTUnwrap(text.range(of: "echo"))
        let ctrlC = try XCTUnwrap(text.range(of: "^C"))
        let first = try XCTUnwrap(text.range(of: "50 cols x 20 rows"))
        let second = try XCTUnwrap(text.range(of: "60 cols x 24 rows"))
        let logout = try XCTUnwrap(text.range(of: "logout"))
        XCTAssertLessThan(echo.lowerBound, ctrlC.lowerBound)
        XCTAssertLessThan(ctrlC.lowerBound, first.lowerBound)
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertLessThan(second.lowerBound, logout.lowerBound)
    }

    func testSendAndResizeAfterCloseThrow() async {
        let transport = DemoTransport(size: TerminalSize(cols: 40, rows: 10))
        await transport.close()
        do {
            try await transport.send(Data("x".utf8))
            XCTFail("send after close must throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .closed)
        }
        do {
            try await transport.resize(TerminalSize(cols: 41, rows: 10))
            XCTFail("resize after close must throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .closed)
        }
    }

    func testCloseIsIdempotent() async {
        let transport = DemoTransport(size: TerminalSize(cols: 40, rows: 10))
        await transport.close()
        await transport.close()
        let events = await collect(transport)
        XCTAssertEqual(closedCount(events), 1)
        if case .closed = events.last {} else { XCTFail("last event must be .closed") }
    }

    func testBackspaceEditsTheLine() async throws {
        let transport = DemoTransport(size: TerminalSize(cols: 40, rows: 10))
        try await transport.send(Data("sizx".utf8))
        try await transport.send(Data([0x7f]))
        try await transport.send(Data("e\r".utf8))
        await transport.close()
        let events = await collect(transport)
        XCTAssertTrue(outputText(events).contains("40 cols x 10 rows"))
    }
}

@MainActor
final class TerminalSessionTests: XCTestCase {
    private final class Sink: TerminalOutputSink {
        var data = Data()
        func feed(_ data: Data) { self.data.append(data) }
    }

    func testSessionStartsOnFirstSizeAndEndsOnClose() async throws {
        var made: DemoTransport?
        let session = TerminalSession(title: "t") { size in
            let transport = DemoTransport(size: size)
            made = transport
            return transport
        }
        let sink = Sink()
        session.attach(sink)
        XCTAssertEqual(session.state, .idle)
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        XCTAssertEqual(session.state, .connecting)

        try await waitUntil { session.state == .running }
        session.userInput(Data("size\r".utf8))
        try await waitUntil { String(decoding: sink.data, as: UTF8.self).contains("30 cols x 12 rows") }

        await made?.close()
        try await waitUntil { session.state == .ended(failure: nil) }
    }

    func testFactoryErrorEndsWithMessage() async throws {
        let session = TerminalSession(title: "t") { _ in throw TransportError.authFailed("no") }
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil { if case .ended(let failure) = session.state { return failure != nil } else { return false } }
        XCTAssertEqual(session.state, .ended(failure: "Authentication failed: no"))
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for condition"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
