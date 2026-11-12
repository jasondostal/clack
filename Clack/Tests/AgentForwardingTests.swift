import ClackSSH
import ClackTransport
import CryptoKit
import XCTest
@testable import Clack

// SSH agent forwarding in the app: the policy (who is asked, when), the session's agent
// (the Allow card, per-session allow, timeouts, off-screen attention, the indicator, the
// toasts and use log), which keys a connection offers and that only the host's own SSH
// session gets them, the host model in storage and sync, and the editor's words.

private func softwareKey(_ name: String, asksEachTime: Bool = false, id: UUID = UUID()) -> AgentOfferedKey {
    let key = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
    return AgentOfferedKey(keyID: id, name: name, asksEachTime: asksEachTime,
                           identity: SSHAgentIdentity(key: key, comment: name, id: id.uuidString))
}

private func request(_ key: AgentOfferedKey, user: String? = "git") -> SSHAgentSignRequest {
    SSHAgentSignRequest(identity: key.identity, data: Data([1, 2, 3]), userAuthUser: user)
}

@MainActor
private func waitUntil(timeout: TimeInterval = 3, _ what: String = "", file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { XCTFail("timed out waiting: \(what)", file: file, line: line); return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

// MARK: - Policy

final class AgentPolicyTests: XCTestCase {
    func testWhoIsAsked() {
        // Ask (the default): the card, unless this session was allowed.
        XCTAssertEqual(AgentPolicy.decide(confirmation: .ask, keyAsksEachTime: false, allowedForSession: false), .ask)
        XCTAssertEqual(AgentPolicy.decide(confirmation: .ask, keyAsksEachTime: false, allowedForSession: true), .allow)
        // Allow while connected: no card.
        XCTAssertEqual(AgentPolicy.decide(confirmation: .allowWhileConnected, keyAsksEachTime: false, allowedForSession: false), .allow)
        // A key that asks each time: Face ID instead of the card, always, whatever the host says.
        for confirmation in AgentForwarding.Confirmation.allCases {
            for allowed in [false, true] {
                XCTAssertEqual(AgentPolicy.decide(confirmation: confirmation, keyAsksEachTime: true, allowedForSession: allowed),
                               .systemPrompt)
            }
        }
        XCTAssertEqual(AgentPolicy.askTimeout, 60)
    }

    func testOffByDefaultAndOnlyTheSignInKey() {
        let keyID = UUID()
        let host = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .key(id: keyID))
        XCTAssertFalse(host.agentForwarding.isEnabled)
        var on = host.agentForwarding
        on.isEnabled = true
        XCTAssertEqual(on.offeredKeyIDs(signInKey: keyID), [keyID])
        XCTAssertEqual(on.confirmation, .ask)
    }
}

// MARK: - The session's agent

@MainActor
final class AgentSessionTests: XCTestCase {
    private var agent: AgentSession!

    override func setUp() async throws {
        agent = AgentSession()
        agent.toastDuration = 30
    }

    private func forwarding(_ keys: [AgentOfferedKey], _ confirmation: AgentForwarding.Confirmation = .ask) -> SSHAgentForwarding {
        agent.forwarding(hostName: "box", keys: keys, confirmation: confirmation)
    }

    /// Starts an authorize in the background; returns its eventual answer.
    private func ask(_ forwarding: SSHAgentForwarding, _ key: AgentOfferedKey) -> Task<Bool, Never> {
        Task { await forwarding.authorize(request(key)) }
    }

    func testAskShowsTheCardAndAllowSigns() async throws {
        let key = softwareKey("laptop key")
        let forwarding = forwarding([key])
        XCTAssertEqual(forwarding.identities.map(\.comment), ["laptop key"])
        let answer = ask(forwarding, key)
        try await waitUntil("the card") { agent.prompt != nil }
        XCTAssertEqual(agent.prompt?.title, "box wants to sign with laptop key")
        XCTAssertTrue(agent.prompt?.detail.contains("as git") == true)
        agent.answer(.allow)
        let allowed = await answer.value
        XCTAssertTrue(allowed)
        XCTAssertNil(agent.prompt)
    }

    func testDenyRefuses() async throws {
        let key = softwareKey("laptop key")
        let answer = ask(forwarding([key]), key)
        try await waitUntil { agent.prompt != nil }
        agent.answer(.deny)
        let allowed = await answer.value
        XCTAssertFalse(allowed)
    }

    /// "Allow for this session": that key signs without the card until the connection
    /// ends; a new connection asks again; another key still asks.
    func testAllowForThisSessionLastsUntilTheConnectionEnds() async throws {
        let laptop = softwareKey("laptop key"), other = softwareKey("other key")
        var forwarding = forwarding([laptop, other])
        let first = ask(forwarding, laptop)
        try await waitUntil { agent.prompt != nil }
        agent.answer(.allowForSession)
        let firstAllowed = await first.value
        XCTAssertTrue(firstAllowed)
        let second = await forwarding.authorize(request(laptop))
        XCTAssertTrue(second, "no card the second time")
        XCTAssertNil(agent.prompt)

        let otherKey = ask(forwarding, other)
        try await waitUntil("another key still asks") { agent.prompt?.keyName == "other key" }
        agent.answer(.deny)
        _ = await otherKey.value

        forwarding = self.forwarding([laptop, other])  // reconnected
        let again = ask(forwarding, laptop)
        try await waitUntil("asks again after reconnecting") { agent.prompt != nil }
        agent.answer(.deny)
        let againAllowed = await again.value
        XCTAssertFalse(againAllowed)
    }

    func testAllowWhileConnectedNeverShowsTheCard() async {
        let key = softwareKey("laptop key")
        let allowed = await forwarding([key], .allowWhileConnected).authorize(request(key))
        XCTAssertTrue(allowed)
        XCTAssertNil(agent.prompt)
    }

    /// A key that asks for Face ID itself gets no card (the system prompt comes from
    /// loading the key, after this says yes).
    func testAKeyThatAsksEachTimeSkipsTheCard() async {
        let key = softwareKey("enclave key", asksEachTime: true)
        let allowed = await forwarding([key]).authorize(request(key))
        XCTAssertTrue(allowed)
        XCTAssertNil(agent.prompt)
    }

    func testAnUnansweredCardIsDeniedAfterTheTimeout() async throws {
        agent.askTimeout = 0.2
        let key = softwareKey("laptop key")
        let forwarding = forwarding([key])
        let started = Date()
        let allowed = await forwarding.authorize(request(key))
        XCTAssertFalse(allowed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertNil(agent.prompt, "the card goes away")
        // The refusal the agent reports then reads as a timeout in the log.
        forwarding.onEvent(.refused(comment: "laptop key", fingerprint: key.identity.fingerprint, reason: .denied))
        try await waitUntil { !agent.log.isEmpty }
        XCTAssertEqual(agent.log.last?.text, "Didn't sign with laptop key: no answer in time")
    }

    func testQuestionsWaitTheirTurn() async throws {
        let a = softwareKey("a"), b = softwareKey("b")
        let forwarding = forwarding([a, b])
        let first = ask(forwarding, a)
        try await waitUntil { agent.prompt?.keyName == "a" }
        let second = ask(forwarding, b)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(agent.prompt?.keyName, "a", "one card at a time")
        agent.answer(.allow)
        try await waitUntil("the next card") { agent.prompt?.keyName == "b" }
        agent.answer(.deny)
        let results = (await first.value, await second.value)
        XCTAssertEqual(results.0, true)
        XCTAssertEqual(results.1, false)
    }

    func testTheConnectionEndingDeniesWhatIsWaitingAndOldConnectionsAreRefused() async throws {
        let key = softwareKey("laptop key")
        let old = forwarding([key])
        let waiting = ask(old, key)
        try await waitUntil { agent.prompt != nil }
        agent.connectionEnded()
        let allowed = await waiting.value
        XCTAssertFalse(allowed)
        XCTAssertNil(agent.prompt)
        _ = forwarding([key])  // a new connection
        let stale = await old.authorize(request(key))
        XCTAssertFalse(stale, "the old connection's agent gets nothing")
    }

    func testAKeyThatWasNotOfferedIsRefused() async {
        let offered = softwareKey("offered"), stranger = softwareKey("stranger")
        let allowed = await forwarding([offered], .allowWhileConnected).authorize(request(stranger))
        XCTAssertFalse(allowed)
    }

    // MARK: Indicator, toasts, use log

    func testStatusFollowsTheServer() async throws {
        let forwarding = forwarding([softwareKey("k")])
        XCTAssertFalse(agent.isForwarding)
        forwarding.onEvent(.started)
        try await waitUntil { agent.isForwarding }
        agent.connectionEnded()
        XCTAssertFalse(agent.isForwarding)

        let refused = self.forwarding([])
        refused.onEvent(.refusedByServer("no forwarding here"))
        try await waitUntil { agent.status == .refused("no forwarding here") }
        XCTAssertEqual(agent.toast?.isWarning, true, "said once, as a warning")
    }

    func testEveryUseIsShownAndLogged() async throws {
        let key = softwareKey("laptop key")
        let forwarding = forwarding([key], .allowWhileConnected)
        forwarding.onEvent(.signed(comment: "laptop key", fingerprint: key.identity.fingerprint))
        try await waitUntil { agent.toast != nil }
        XCTAssertEqual(agent.toast?.text, "Signed with laptop key")
        XCTAssertEqual(agent.toast?.isWarning, false)
        forwarding.onEvent(.refused(comment: "laptop key", fingerprint: key.identity.fingerprint, reason: .sha1Refused))
        try await waitUntil { agent.log.count == 2 }
        XCTAssertEqual(agent.log.map(\.signed), [true, false])
        XCTAssertEqual(agent.toast?.text, "Didn't sign with laptop key: the server wanted an SHA-1 RSA signature")
    }

    func testUsesWhileAwayAreSummedUpOnReturn() async throws {
        let key = softwareKey("laptop key")
        let forwarding = forwarding([key], .allowWhileConnected)
        agent.setOnScreen(false)
        forwarding.onEvent(.signed(comment: "laptop key", fingerprint: key.identity.fingerprint))
        try await waitUntil { agent.log.count == 1 }
        XCTAssertNil(agent.toast, "nothing to see off screen")
        agent.setOnScreen(true)
        XCTAssertEqual(agent.toast?.text, "Signed with laptop key while you were away")

        agent.setOnScreen(false)
        for _ in 0..<3 { forwarding.onEvent(.signed(comment: "laptop key", fingerprint: key.identity.fingerprint)) }
        forwarding.onEvent(.refused(comment: "laptop key", fingerprint: key.identity.fingerprint, reason: .denied))
        try await waitUntil { agent.log.count == 5 }
        agent.setOnScreen(true)
        XCTAssertEqual(agent.toast?.text, "Signed 3 times with laptop key while you were away, 1 refused")
        XCTAssertEqual(agent.toast?.isWarning, true)
    }

    func testTheUseLogIsBounded() async throws {
        let key = softwareKey("k")
        let forwarding = forwarding([key], .allowWhileConnected)
        for _ in 0..<(AgentSession.logLimit + 5) {
            forwarding.onEvent(.signed(comment: "k", fingerprint: key.identity.fingerprint))
        }
        try await waitUntil { agent.log.count == AgentSession.logLimit }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(agent.log.count, AgentSession.logLimit)
    }
}

// MARK: - In a session: off-screen attention, the menu's indicator

@MainActor
final class AgentSessionControllerTests: XCTestCase {
    func testACardOffScreenMarksTheSessionAndAnsweringClearsIt() async throws {
        let host = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .password)
        let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let manager = SessionManager { target, title in
            SessionController(target: target, title: title, carriers: CarrierConnectors(ssh: { _, _, _, _, _ in CapturingTransport() },
                                                                                       mosh: { _, _, _, _, _ in CapturingTransport() }),
                              credentials: InMemoryCredentials(passwords: [host.id: "pw"]), knownHosts: knownHosts,
                              initialInput: nil)
        }
        guard case .opened(let id) = manager.open(.host(host)), let controller = manager.controller(id) else {
            return XCTFail("not opened")
        }
        defer { manager.end(id) }
        let key = softwareKey("laptop key")
        let forwarding = controller.agent.forwarding(hostName: "box", keys: [key], confirmation: .ask)
        forwarding.onEvent(.started)
        try await waitUntil("the indicator") { manager.summary(controller).forwardsAgent }

        manager.leave()  // off screen
        let answer = Task { await forwarding.authorize(request(key)) }
        try await waitUntil("needs you") { controller.attention == .agentSign }
        XCTAssertTrue(SessionAttention.agentSign.isQuestion)
        XCTAssertEqual(SessionManager.status(of: controller), "Needs you: key use")
        XCTAssertEqual(manager.attentionCount(excluding: nil), 1)

        manager.show(id)  // back: the card is there, the mark is gone
        XCTAssertNil(controller.attention)
        XCTAssertNotNil(controller.agent.prompt)
        controller.agent.answer(.allow)
        let allowed = await answer.value
        XCTAssertTrue(allowed)
    }

    func testAnUnansweredCardOffScreenTimesOutAndClearsTheMark() async throws {
        let host = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .password)
        let controller = SessionController(target: .host(host), carriers: CarrierConnectors(ssh: { _, _, _, _, _ in CapturingTransport() },
                                                                                            mosh: { _, _, _, _, _ in CapturingTransport() }),
                                           credentials: InMemoryCredentials(), initialInput: nil)
        defer { controller.close() }
        controller.setOnScreen(false)
        controller.agent.askTimeout = 0.3
        let key = softwareKey("laptop key")
        let forwarding = controller.agent.forwarding(hostName: "box", keys: [key], confirmation: .ask)
        let answer = Task { await forwarding.authorize(request(key)) }
        try await waitUntil { controller.attention == .agentSign }
        let allowed = await answer.value
        XCTAssertFalse(allowed)
        XCTAssertNil(controller.attention, "the question is gone")
    }
}

// MARK: - Which connections forward, with which keys

/// Records the agent forwarding each carrier was handed (AgentForwardingContext.current).
private final class AgentCarriers: @unchecked Sendable {
    struct Call { var carrier: Carrier; var forwarding: SSHAgentForwarding? }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.withLock { _calls } }

    var connectors: CarrierConnectors {
        func connect(_ carrier: Carrier) -> CarrierConnect {
            { [self] _, _, _, _, _ in
                let forwarding = AgentForwardingContext.current
                lock.withLock { _calls.append(Call(carrier: carrier, forwarding: forwarding)) }
                return CapturingTransport()
            }
        }
        return CarrierConnectors(ssh: connect(.ssh), mosh: connect(.mosh))
    }
}

/// Device-bound keys too (the fakes elsewhere have none).
private final class AgentCredentials: CredentialSource, @unchecked Sendable {
    let base: InMemoryCredentials
    var devices: [UUID: DeviceKeyInfo] = [:]
    var deviceKeys: [UUID: SSHSigningKey] = [:]
    private let lock = NSLock()
    private var _loads: [String] = []
    var loads: [String] { lock.withLock { _loads } }

    init(keys: [UUID: StoredKeyMaterial] = [:]) { base = InMemoryCredentials(keys: keys) }

    func password(hostID: UUID) async throws -> String? { try await base.password(hostID: hostID) }
    func setPassword(_ password: String, hostID: UUID) async throws { try await base.setPassword(password, hostID: hostID) }
    func keyMaterial(id: UUID) async throws -> StoredKeyMaterial? { try await base.keyMaterial(id: id) }
    func setPassphrase(_ passphrase: String, keyID: UUID) async throws { try await base.setPassphrase(passphrase, keyID: keyID) }
    func deviceSigningKey(id: UUID, reason: String) async throws -> (any SigningKey)? {
        lock.withLock { _loads.append(reason) }
        return deviceKeys[id]
    }
    func deviceKeyInfo(id: UUID) async throws -> DeviceKeyInfo? { devices[id] }
}

@MainActor
final class AgentConnectTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 24)
    private let laptopID = UUID(), workID = UUID(), enclaveID = UUID()
    private var laptop: SSHKeyFormat.GeneratedKey!
    private var work: SSHKeyFormat.GeneratedKey!
    private var credentials: AgentCredentials!

    override func setUp() async throws {
        laptop = SSHKeyFormat.generateEd25519(comment: "laptop key")
        work = SSHKeyFormat.generateEd25519(comment: "work key")
        credentials = AgentCredentials(keys: [
            laptopID: StoredKeyMaterial(name: "laptop key", openSSH: laptop.privateKeyOpenSSH, passphrase: nil),
            workID: StoredKeyMaterial(name: "work key", openSSH: work.privateKeyOpenSSH, passphrase: nil),
        ])
        let enclave = SSHSigningKey(p256: P256.Signing.PrivateKey())
        credentials.devices[enclaveID] = DeviceKeyInfo(name: "phone enclave", publicKeyLine: enclave.publicKeyLine(comment: "phone enclave"),
                                                       requiresUserPresence: true)
        credentials.deviceKeys[enclaveID] = enclave
    }

    private func connector(_ carriers: AgentCarriers, hosts: [HostProfile] = [], withAgent: Bool = true) -> HostConnector {
        let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let connector = HostConnector(credentials: credentials, knownHosts: knownHosts, carriers: carriers.connectors,
                                      canSaveSecrets: true, askHostKey: { _ in true }, askSecret: { _ in CredentialAnswer(secret: "pw", save: false) })
        connector.lookupHost = { id in hosts.first { $0.id == id } }
        connector.agent = withAgent ? AgentSession() : nil
        return connector
    }

    private func host(_ carrier: Carrier = .ssh, auth: AuthMethod? = nil, forwarding: AgentForwarding? = nil) -> HostProfile {
        HostProfile(name: "box", hostname: "box.example", username: "me", auth: auth ?? .key(id: laptopID), carrier: carrier,
                    agentForwarding: forwarding ?? AgentForwarding(isEnabled: true))
    }

    func testAnSSHHostWithItOnOffersOnlyItsSignInKey() async throws {
        let carriers = AgentCarriers()
        _ = try await connector(carriers).connect(host(), size: size)
        let forwarding = try XCTUnwrap(carriers.calls.first?.forwarding)
        XCTAssertEqual(forwarding.identities.map(\.publicKeyLine), [laptop.publicKeyLine])
    }

    func testExtraKeysFollowTheSignInKeyInOrder() async throws {
        let carriers = AgentCarriers()
        let setting = AgentForwarding(isEnabled: true, extraKeyIDs: [enclaveID, workID, laptopID])
        _ = try await connector(carriers).connect(host(forwarding: setting), size: size)
        let forwarding = try XCTUnwrap(carriers.calls.first?.forwarding)
        XCTAssertEqual(forwarding.identities.map(\.comment), ["laptop key", "phone enclave", "work key"])
    }

    func testAPasswordHostOffersOnlyWhatWasPicked() async throws {
        let carriers = AgentCarriers()
        _ = try await connector(carriers).connect(host(auth: .password), size: size)
        XCTAssertEqual(carriers.calls.first?.forwarding?.identities.count, 0, "forwarded, with nothing to offer")
        let picked = AgentCarriers()
        _ = try await connector(picked).connect(host(auth: .password, forwarding: AgentForwarding(isEnabled: true, extraKeyIDs: [workID])),
                                                size: size)
        XCTAssertEqual(picked.calls.first?.forwarding?.identities.map(\.comment), ["work key"])
    }

    func testOffMoshAndNoSessionAgentForwardNothing() async throws {
        for (host, withAgent) in [(host(forwarding: .off), true), (host(.mosh), true), (host(), false)] {
            let carriers = AgentCarriers()
            _ = try await connector(carriers, withAgent: withAgent).connect(host, size: size)
            XCTAssertEqual(carriers.calls.count, 1)
            XCTAssertNil(carriers.calls.first?.forwarding, "\(host.carrier) \(host.agentForwarding)")
        }
    }

    /// Through a jump host: the hop gets nothing, the host itself gets the agent.
    func testJumpHostsNeverGetIt() async throws {
        let bastion = HostProfile(name: "bastion", hostname: "bastion.example", username: "me", auth: .key(id: workID),
                                  agentForwarding: AgentForwarding(isEnabled: true))
        var target = host()
        target.jumpHostID = bastion.id
        let carriers = AgentCarriers()
        let connector = connector(carriers, hosts: [bastion, target])
        let hops = Box<SSHAgentForwarding?>()
        connector.openJump = { _, _, _, _ in
            hops.append(AgentForwardingContext.current)
            throw SSHJumpError(hop: "bastion", endpoint: "me@bastion.example", error: .connectFailed("stop here"))
        }
        _ = try? await connector.connect(target, size: size)
        XCTAssertEqual(hops.values.count, 1)
        XCTAssertNil(hops.values.first ?? nil, "the jump host's connection has no agent")
    }

    /// Files signs in through the same loop but never connects a terminal: no agent.
    func testFilesNeverForward() async throws {
        let carriers = AgentCarriers()
        let connector = connector(carriers)
        let seen = try await connector.signIn(host()) { _, _, _ in AgentForwardingContext.current }
        XCTAssertNil(seen)
    }

    func testEncryptedKeysNeedTheirPassphraseAndMissingKeysAreSkipped() async throws {
        let encrypted = try XCTUnwrap(Self.encryptedKey)
        let lockedID = UUID(), savedID = UUID()
        credentials = AgentCredentials(keys: [
            laptopID: StoredKeyMaterial(name: "laptop key", openSSH: laptop.privateKeyOpenSSH, passphrase: nil),
            lockedID: StoredKeyMaterial(name: "locked", openSSH: encrypted, passphrase: nil),
            savedID: StoredKeyMaterial(name: "saved passphrase", openSSH: encrypted, passphrase: "secret"),
        ])
        let carriers = AgentCarriers()
        let setting = AgentForwarding(isEnabled: true, extraKeyIDs: [lockedID, UUID(), savedID])
        _ = try await connector(carriers).connect(host(forwarding: setting), size: size)
        XCTAssertEqual(carriers.calls.first?.forwarding?.identities.map(\.comment), ["laptop key", "saved passphrase"])
    }

    /// An Ask-each-time enclave key is loaded (Face ID) for each signature, with words
    /// naming the host and the key; the card is skipped for it.
    func testAnEnclaveKeyIsLoadedPerSignatureWithItsOwnPrompt() async throws {
        let offered = await AgentKeys.offered(id: enclaveID, hostName: "box", typedPassphrase: nil, credentials: credentials)
        let key = try XCTUnwrap(offered)
        XCTAssertTrue(key.asksEachTime)
        XCTAssertEqual(key.identity.comment, "phone enclave")
        let agent = AgentSession()
        let forwarding = agent.forwarding(hostName: "box", keys: [key], confirmation: .ask)
        let allowed = await forwarding.authorize(request(key))
        XCTAssertTrue(allowed, "Face ID is the question for this key")
        XCTAssertNil(agent.prompt)
        XCTAssertTrue(credentials.loads.isEmpty, "loaded only when it signs, by the agent")
    }

    /// An encrypted-looking OpenSSH key file (aes256-ctr, bcrypt): its clear header holds
    /// a real Ed25519 public key, its "encrypted" section is filler. Enough for listing,
    /// which is all an encrypted key gets without its passphrase (no key material here).
    private static let encryptedKey: String? = {
        func string(_ bytes: [UInt8]) -> [UInt8] {
            let n = UInt32(bytes.count)
            return [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] + bytes
        }
        let publicBlob = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey()).publicKeyBlob
        var file = Array("openssh-key-v1".utf8) + [0]
        file += string(Array("aes256-ctr".utf8)) + string(Array("bcrypt".utf8))
        file += string(string(Array(repeating: 7, count: 16)) + [0, 0, 0, 16])  // salt, rounds
        file += [0, 0, 0, 1] + string([UInt8](publicBlob)) + string(Array(repeating: 0, count: 48))
        let body = Data(file).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
    }()
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [T] = []
    func append(_ value: T) { lock.withLock { stored.append(value) } }
    var values: [T] { lock.withLock { stored } }
}

// MARK: - The host model: storage, sync, the editor

@MainActor
final class AgentHostModelTests: XCTestCase {
    func testTheSettingSurvivesARelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HostStore(directory: directory)
        let host = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .key(id: UUID()),
                               agentForwarding: AgentForwarding(isEnabled: true, extraKeyIDs: [UUID()], confirmation: .allowWhileConnected))
        try store.save(host)
        XCTAssertEqual(HostStore(directory: directory).host(id: host.id)?.agentForwarding, host.agentForwarding)
    }

    func testSyncRecordsWithoutItAreUnchangedAndOldOnesReadAsOff() throws {
        let plain = HostProfile(name: "plain", hostname: "plain.example", username: "me", auth: .password)
        XCTAssertFalse(String(decoding: SyncCoding.encode(plain), as: UTF8.self).contains("agentForwarding"))

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var host = plain
        let before = HostRecord(host: host, modified: t0, rank: 1, rankModified: t0)
        host.agentForwarding = AgentForwarding(isEnabled: true)
        let after = HostRecord(host: host, modified: t0.addingTimeInterval(5), rank: 1, rankModified: t0)
        XCTAssertEqual(HostMerge.merge(before, after)?.host?.agentForwarding.isEnabled, true)
        XCTAssertEqual(HostMerge.merge(after, before)?.host?.agentForwarding.isEnabled, true, "both directions agree")
        XCTAssertEqual(SyncCoding.decode(HostRecord.self, from: SyncCoding.encode(after)), after)

        let json = #"{"v":1,"host":{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","hostname":"old.example.net","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"},"modified":800000000,"rank":2,"rankModified":800000000}"#
        let old = try XCTUnwrap(SyncCoding.decode(HostRecord.self, from: Data(json.utf8)))
        XCTAssertEqual(old.host?.agentForwarding, .off)
    }

    func testEditorWords() {
        XCTAssertTrue(AgentEditorText.warning.hasPrefix("Only for servers you trust"))
        XCTAssertEqual(AgentEditorText.warning.filter { $0 == "." }.count, 1, "one sentence")
        let key = UUID()
        // Mosh: said whether it is on or off (nothing runs over mosh).
        XCTAssertEqual(AgentEditorText.note(carrier: .mosh, setting: .off, signInKey: key), AgentEditorText.notOverMosh)
        XCTAssertEqual(AgentEditorText.note(carrier: .mosh, setting: AgentForwarding(isEnabled: true), signInKey: key),
                       AgentEditorText.notOverMosh)
        XCTAssertTrue(AgentEditorText.notOverMosh.contains("mosh"))
        // SSH with a key: nothing to add. A password host with nothing picked: says so.
        XCTAssertNil(AgentEditorText.note(carrier: .ssh, setting: AgentForwarding(isEnabled: true), signInKey: key))
        XCTAssertEqual(AgentEditorText.note(carrier: .ssh, setting: AgentForwarding(isEnabled: true), signInKey: nil), AgentEditorText.noKey)
        XCTAssertNil(AgentEditorText.note(carrier: .ssh, setting: AgentForwarding(isEnabled: true, extraKeyIDs: [key]), signInKey: nil))
        XCTAssertNil(AgentEditorText.note(carrier: .ssh, setting: .off, signInKey: nil))
    }
}
