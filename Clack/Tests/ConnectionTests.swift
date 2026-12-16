import ClackTransport
import XCTest
@testable import Clack

/// A transport the test drives by hand: it yields whatever events the test pushes.
final class ScriptedTransport: TerminalTransport, @unchecked Sendable {
    let label: String
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    init(label: String = "") {
        self.label = label
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
    }

    func push(_ event: TransportEvent) {
        continuation.yield(event)
        if case .closed = event { continuation.finish() }
    }

    func send(_ bytes: Data) async throws {}
    func resize(_ size: TerminalSize) async throws {}
    func close() async { push(.closed(nil)) }
}

/// Records every connect call and answers from a script.
final class FakeCarriers: @unchecked Sendable {
    struct Call { var carrier: Carrier; var credential: Credential }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.withLock { _calls } }
    /// Decides each attempt: return nil to succeed, or an error to throw.
    var verdict: @Sendable (Credential) -> Error? = { _ in nil }

    var connectors: CarrierConnectors {
        CarrierConnectors(ssh: connect(.ssh), mosh: connect(.mosh), rex: { [self] _ in connect(.rex) })
    }

    private func connect(_ carrier: Carrier) -> CarrierConnect {
        { [self] _, credential, _, _, _ in
            lock.withLock { _calls.append(Call(carrier: carrier, credential: credential)) }
            if let error = verdict(credential) { throw error }
            return ScriptedTransport(label: carrier.rawValue)
        }
    }
}

@MainActor
private func makeConnector(credentials: InMemoryCredentials, carriers: FakeCarriers, canSave: Bool = true,
                           answers: [CredentialAnswer?], asked: @escaping (CredentialRequest) -> Void)
    -> HostConnector {
    var remaining = answers
    let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString))
    return HostConnector(
        credentials: credentials, knownHosts: knownHosts, carriers: carriers.connectors, canSaveSecrets: canSave,
        askHostKey: { _ in true },
        askSecret: { request in
            asked(request)
            return remaining.isEmpty ? nil : remaining.removeFirst()
        })
}

private let size = TerminalSize(cols: 80, rows: 24)

@MainActor
final class CarrierSelectionTests: XCTestCase {
    func testHostCarrierPicksTheTransport() async throws {
        let carriers = FakeCarriers()
        var ssh = HostProfile(name: "a", hostname: "a.example.net", username: "u", auth: .password)
        var mosh = HostProfile(name: "b", hostname: "b.example.net", username: "u", auth: .password, carrier: .mosh)
        ssh.port = 22
        mosh.port = 22
        let credentials = InMemoryCredentials(passwords: [ssh.id: "p", mosh.id: "p"])
        let connector = makeConnector(credentials: credentials, carriers: carriers, answers: [], asked: { _ in })

        let first = try await connector.connect(mosh, size: size) as? ScriptedTransport
        let second = try await connector.connect(ssh, size: size) as? ScriptedTransport
        var rex = ssh
        rex.carrier = .rex
        let third = try await connector.connect(rex, size: size) as? ScriptedTransport
        XCTAssertEqual(third?.label, "rex")
        XCTAssertEqual(first?.label, "mosh")
        XCTAssertEqual(second?.label, "ssh")
        XCTAssertEqual(carriers.calls.map(\.carrier), [.mosh, .ssh, .rex])
    }

    func testCarrierLabelsForTheSessionBar() {
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password, carrier: .mosh)
        XCTAssertEqual(SessionTarget.host(host).carrierLabel, "mosh")
        XCTAssertEqual(SessionTarget.quick(HostProfile(name: "q", hostname: "q", username: "u", auth: .password)).carrierLabel, "ssh")
        XCTAssertEqual(SessionTarget.demo.carrierLabel, "demo")
    }

    func testOldHostsDecodeAsSSH() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"a","hostname":"a","port":22,"username":"u","auth":{"password":{}}}"#
        let host = try JSONDecoder().decode(HostProfile.self, from: Data(json.utf8))
        XCTAssertEqual(host.carrier, .ssh)
    }
}

@MainActor
final class CredentialPromptFlowTests: XCTestCase {
    private let rejected = TransportError.authFailed("Permission denied: the server rejected the password for u.")

    func testMissingPasswordPromptsRetriesOnRejectionThenSucceeds() async throws {
        let carriers = FakeCarriers()
        carriers.verdict = { [rejected] credential in
            if case .password("right") = credential { return nil }
            return rejected
        }
        let host = HostProfile(name: "a", hostname: "a.example.net", port: 2222, username: "u", auth: .password)
        let credentials = InMemoryCredentials()
        var requests: [CredentialRequest] = []
        let connector = makeConnector(
            credentials: credentials, carriers: carriers,
            answers: [CredentialAnswer(secret: "wrong", save: true), CredentialAnswer(secret: "right", save: true)],
            asked: { requests.append($0) })

        let transport = try await connector.connect(host, size: size)
        XCTAssertNotNil(transport)

        // Missing → prompt (no failure shown); rejected → prompt again with the reason.
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].kind, .password)
        XCTAssertNil(requests[0].failure)
        XCTAssertEqual(requests[0].account, "u@a.example.net:2222")
        XCTAssertTrue(requests[0].canSave)
        XCTAssertEqual(requests[1].failure, "Permission denied: the server rejected the password for u.")
        // One server attempt per answer: never a retry the user didn't ask for.
        XCTAssertEqual(carriers.calls.count, 2)
        // Saved only after it worked, and only the password that worked.
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertEqual(saved, "right")

        // Reconnect in the same session reuses the typed password without asking.
        _ = try await connector.connect(host, size: size)
        XCTAssertEqual(requests.count, 2)
    }

    func testSaveToggleOffSavesNothingAndForgetDropsTypedSecret() async throws {
        let carriers = FakeCarriers()
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let credentials = InMemoryCredentials()
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: credentials, carriers: carriers,
                                      answers: [CredentialAnswer(secret: "pw", save: false),
                                                CredentialAnswer(secret: "pw", save: false)],
                                      asked: { requests.append($0) })
        _ = try await connector.connect(host, size: size)
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertNil(saved)
        connector.forgetTypedSecret()
        _ = try await connector.connect(host, size: size)
        XCTAssertEqual(requests.count, 2)
    }

    func testSavedPasswordIsUsedWithoutAskingAndRejectionAsks() async throws {
        let carriers = FakeCarriers()
        carriers.verdict = { [rejected] credential in
            if case .password("new") = credential { return nil }
            return rejected
        }
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let credentials = InMemoryCredentials(passwords: [host.id: "old"])
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: credentials, carriers: carriers,
                                      answers: [CredentialAnswer(secret: "new", save: false)],
                                      asked: { requests.append($0) })
        _ = try await connector.connect(host, size: size)
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotNil(requests[0].failure)
        XCTAssertEqual(carriers.calls.count, 2)
    }

    func testFailuresThatAreNotAWrongSecretDoNotPrompt() async throws {
        let carriers = FakeCarriers()
        carriers.verdict = { _ in TransportError.authFailed("The server does not accept password authentication (it accepts: publickey).") }
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: InMemoryCredentials(passwords: [host.id: "pw"]), carriers: carriers,
                                      answers: [CredentialAnswer(secret: "x", save: false)],
                                      asked: { requests.append($0) })
        do {
            _ = try await connector.connect(host, size: size)
            XCTFail("expected authFailed")
        } catch {
            guard case TransportError.authFailed = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(carriers.calls.count, 1)
    }

    func testCancelEndsTheAttempt() async throws {
        let carriers = FakeCarriers()
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let connector = makeConnector(credentials: InMemoryCredentials(), carriers: carriers, answers: [nil],
                                      asked: { _ in })
        do {
            _ = try await connector.connect(host, size: size)
            XCTFail("expected cancel")
        } catch {
            XCTAssertEqual(error as? CredentialError, .promptCancelled)
        }
        XCTAssertTrue(carriers.calls.isEmpty)
    }

    func testQuickConnectHostNeverSaves() async throws {
        let carriers = FakeCarriers()
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let credentials = InMemoryCredentials()
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: credentials, carriers: carriers, canSave: false,
                                      answers: [CredentialAnswer(secret: "pw", save: true)],
                                      asked: { requests.append($0) })
        _ = try await connector.connect(host, size: size)
        XCTAssertEqual(requests.first?.canSave, false)
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertNil(saved)
    }

    func testEncryptedKeyWithoutPassphrasePromptsAndRetries() async throws {
        let keyID = UUID()
        let credentials = InMemoryCredentials(keys: [keyID: StoredKeyMaterial(
            name: "laptop", openSSH: OpenSSHKeyInfoTests.fakeKey(cipher: "aes256-ctr"), passphrase: nil)])
        let carriers = FakeCarriers()
        carriers.verdict = { credential in
            if case .privateKey(_, "right") = credential { return nil }
            return TransportError.authFailed("Could not decrypt the private key: wrong passphrase?")
        }
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .key(id: keyID))
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: credentials, carriers: carriers,
                                      answers: [CredentialAnswer(secret: "wrong", save: false),
                                                CredentialAnswer(secret: "right", save: true)],
                                      asked: { requests.append($0) })
        _ = try await connector.connect(host, size: size)
        XCTAssertEqual(requests.map(\.kind), [.passphrase(keyName: "laptop"), .passphrase(keyName: "laptop")])
        XCTAssertNotNil(requests[1].failure)
        let stored = try await credentials.keyMaterial(id: keyID)
        XCTAssertEqual(stored?.passphrase, "right")
    }

    func testUnencryptedKeyNeverPrompts() async throws {
        let keyID = UUID()
        let credentials = InMemoryCredentials(keys: [keyID: StoredKeyMaterial(
            name: "k", openSSH: OpenSSHKeyInfoTests.fakeKey(cipher: "none"), passphrase: nil)])
        let carriers = FakeCarriers()
        carriers.verdict = { _ in TransportError.authFailed("Permission denied: the server rejected the key for u (is it in authorized_keys?).") }
        var requests: [CredentialRequest] = []
        let connector = makeConnector(credentials: credentials, carriers: carriers, answers: [],
                                      asked: { requests.append($0) })
        let host = HostProfile(name: "a", hostname: "a", username: "u", auth: .key(id: keyID))
        do { _ = try await connector.connect(host, size: size); XCTFail("expected authFailed") } catch {}
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(carriers.calls.count, 1)
    }
}

final class OpenSSHKeyInfoTests: XCTestCase {
    /// The unencrypted header of an openssh-key-v1 blob, enough for the cipher check.
    static func fakeKey(cipher: String) -> String {
        var bytes = Array("openssh-key-v1".utf8) + [0]
        let name = Array(cipher.utf8)
        bytes += [0, 0, 0, UInt8(name.count)] + name
        bytes += [0, 0, 0, 4] + Array("none".utf8) + [UInt8](repeating: 0x41, count: 40)
        let body = Data(bytes).base64EncodedString(options: .lineLength64Characters)
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    func testCipherDetection() {
        XCTAssertTrue(OpenSSHKeyInfo.isEncrypted(Self.fakeKey(cipher: "aes256-ctr")))
        XCTAssertFalse(OpenSSHKeyInfo.isEncrypted(Self.fakeKey(cipher: "none")))
        XCTAssertEqual(OpenSSHKeyInfo.cipherName(Self.fakeKey(cipher: "aes128-ctr")), "aes128-ctr")
        XCTAssertFalse(OpenSSHKeyInfo.isEncrypted("not a key"))
    }
}

@MainActor
final class LinkHealthTests: XCTestCase {
    func testStalledThenLiveDrivesTheBannerAndKeepsTheSessionOpen() async throws {
        let transport = ScriptedTransport()
        let session = TerminalSession(title: "t") { _ in transport }
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil { session.state == .running }
        XCTAssertNil(session.stalledSince)

        let since = Date(timeIntervalSince1970: 1_000)
        transport.push(.connectivity(.stalled(since: since)))
        try await waitUntil { session.stalledSince == since }
        XCTAssertEqual(session.state, .running, "stalled is not closed")

        // Typing while stalled still goes to the transport (mosh queues it).
        session.userInput(Data("x".utf8))

        transport.push(.connectivity(.live))
        try await waitUntil { session.stalledSince == nil }
        XCTAssertEqual(session.state, .running)

        // Stalled again, then the session ends: the banner goes with it.
        transport.push(.connectivity(.stalled(since: since)))
        try await waitUntil { session.stalledSince != nil }
        transport.push(.closed(TransportError.connectionLost("gone")))
        try await waitUntil { if case .ended = session.state { return true } else { return false } }
        XCTAssertNil(session.stalledSince)
        XCTAssertTrue(session.hasRun)
    }

    func testDemoStallScriptEmitsStalledThenLive() async throws {
        let transport = DemoTransport(size: TerminalSize(cols: 40, rows: 10),
                                      stall: .init(stallAfter: 0.05, silentFor: 10, liveAfter: 0.15))
        var seen: [Connectivity] = []
        for await event in transport.events {
            if case .connectivity(let c) = event {
                seen.append(c)
                if c == .live { await transport.close() }
            }
        }
        XCTAssertEqual(seen.count, 2)
        guard case .stalled(let since)? = seen.first else { return XCTFail("first must be stalled") }
        XCTAssertLessThan(since, Date().addingTimeInterval(-9))
        XCTAssertEqual(seen.last, .live)
    }

    func testBannerText() {
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(LinkHealth.bannerText(stalledSince: start, now: start.addingTimeInterval(12.7)), "No contact for 12 s")
        XCTAssertEqual(LinkHealth.bannerText(stalledSince: start, now: start.addingTimeInterval(125)), "No contact for 2 min 05 s")
        XCTAssertEqual(LinkHealth.bannerText(stalledSince: start, now: start.addingTimeInterval(3780)), "No contact for 1 h 03 min")
        XCTAssertEqual(LinkHealth.bannerText(stalledSince: start, now: start.addingTimeInterval(-3)), "No contact for 0 s")
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for condition"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

final class QuickConnectParsingTests: XCTestCase {
    func testForms() throws {
        XCTAssertEqual(try QuickConnectAddress.parse("root@10.0.0.1"),
                       QuickConnectAddress(username: "root", hostname: "10.0.0.1", port: 22))
        XCTAssertEqual(try QuickConnectAddress.parse("  pi@raspberrypi.local:2222 "),
                       QuickConnectAddress(username: "pi", hostname: "raspberrypi.local", port: 2222))
        XCTAssertEqual(try QuickConnectAddress.parse("admin@[fd00::1]:2200"),
                       QuickConnectAddress(username: "admin", hostname: "fd00::1", port: 2200))
        XCTAssertEqual(try QuickConnectAddress.parse("admin@[fe80::1%en0]"),
                       QuickConnectAddress(username: "admin", hostname: "fe80::1%en0", port: 22))
        // Unbracketed IPv6: the whole thing is the address, no port.
        XCTAssertEqual(try QuickConnectAddress.parse("u@fd00::2"),
                       QuickConnectAddress(username: "u", hostname: "fd00::2", port: 22))
        // An @ in the user name: split at the last one.
        XCTAssertEqual(try QuickConnectAddress.parse("me@corp@jump.example.net"),
                       QuickConnectAddress(username: "me@corp", hostname: "jump.example.net", port: 22))
    }

    func testRejects() {
        XCTAssertThrowsError(try QuickConnectAddress.parse("10.0.0.1")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingUser) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("@10.0.0.1")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingUser) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingHost) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@host:0")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .badPort) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@host:70000")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .badPort) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@host:ssh")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .badPort) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@[fd00::1")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingHost) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@[fd00::1]2222")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .badPort) }
        XCTAssertThrowsError(try QuickConnectAddress.parse("root@my host")) { XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingHost) }
    }
}

final class KnownHostsListTests: XCTestCase {
    private let a = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaaa")
    private let b = HostKey(algorithm: "ecdsa-sha2-nistp256", fingerprint: "SHA256:bbbb")

    func testListAndForget() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KnownHostsStore(directory: directory)
        try store.trust(a, hostname: "h.example.net", port: 22)
        try store.trust(b, hostname: "fd00::1", port: 2200)
        XCTAssertEqual(store.all(), [
            KnownHostEntry(hostname: "fd00::1", port: 2200, key: b),
            KnownHostEntry(hostname: "h.example.net", port: 22, key: a),
        ])

        try store.forget(hostname: "fd00::1", port: 2200)
        let reloaded = KnownHostsStore(directory: directory)
        XCTAssertEqual(reloaded.all(), [KnownHostEntry(hostname: "h.example.net", port: 22, key: a)])
        XCTAssertNil(reloaded.key(hostname: "fd00::1", port: 2200))
    }

    func testEntryNamesRoundTrip() {
        for (host, port) in [("h", 22), ("h", 2222), ("fd00::1", 22), ("fd00::1", 2200)] {
            let parsed = KnownHostsStore.parseEntryName(KnownHostsStore.entryName(hostname: host, port: port))
            XCTAssertEqual(parsed.hostname, host)
            XCTAssertEqual(parsed.port, port)
        }
    }

    func testDeleteKeyWarningNamesTheHosts() {
        XCTAssertFalse(KeyListView.deleteWarning(users: []).contains("won't be able"))
        XCTAssertTrue(KeyListView.deleteWarning(users: ["nas"]).hasPrefix("nas uses this key"))
        XCTAssertTrue(KeyListView.deleteWarning(users: ["nas", "pi"]).hasPrefix("nas, pi use this key"))
    }
}
