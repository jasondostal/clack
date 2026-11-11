import ClackSSH
import ClackTransport
import XCTest
@testable import Clack

// Jump hosts and port forwards in the app: the host model, its storage and sync, the
// editor's checks, deleting a jump host, the connect path's route errors and per-hop
// prompts, and the forwards state model.

private func host(_ name: String, via: HostProfile? = nil, forwards: [PortForward] = []) -> HostProfile {
    HostProfile(name: name, hostname: name + ".example.net", username: "user", auth: .password,
                jumpHostID: via?.id, forwards: forwards)
}

private let grafanaForward = PortForward(localPort: 3000, destinationHost: "localhost", destinationPort: 3000, label: "grafana")

// MARK: - Storage

@MainActor
final class TunnelHostStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testJumpHostAndForwardsSurviveARelaunch() throws {
        let store = HostStore(directory: directory)
        let bastion = host("bastion")
        let db = host("db", via: bastion, forwards: [grafanaForward, PortForward(kind: .dynamic, localPort: 1080)])
        try store.save(bastion)
        try store.save(db)
        let reloaded = HostStore(directory: directory)
        XCTAssertEqual(reloaded.host(id: db.id), db)
        XCTAssertEqual(reloaded.host(id: db.id)?.jumpHostID, bastion.id)
        XCTAssertEqual(reloaded.host(id: db.id)?.forwards.count, 2)
    }

    func testAHostsFileFromBeforeJumpHostsLoads() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = #"{"version":2,"hosts":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","hostname":"old.example.net","port":22,"username":"u","auth":{"password":{}},"carrier":"mosh"}]}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("hosts.json"))
        let store = HostStore(directory: directory)
        XCTAssertEqual(store.hosts.map(\.name), ["old"])
        XCTAssertNil(store.hosts.first?.jumpHostID)
        XCTAssertEqual(store.hosts.first?.forwards, [])
        XCTAssertEqual(store.hosts.first?.carrier, .mosh)
    }

    func testDeletingAJumpHostClearsTheReferencesAndSyncsThem() throws {
        let store = HostStore(directory: directory)
        let bastion = host("bastion")
        let db = host("db", via: bastion)
        let web = host("web", via: bastion)
        let other = host("other")
        for h in [bastion, db, web, other] { try store.save(h) }
        XCTAssertEqual(Set(store.hostsJumping(through: bastion.id).map(\.name)), ["db", "web"])

        var changed: Set<UUID> = []
        store.onLocalChange = { changed.formUnion($0) }
        try store.delete(id: bastion.id)
        XCTAssertNil(store.host(id: db.id)?.jumpHostID)
        XCTAssertNil(store.host(id: web.id)?.jumpHostID)
        XCTAssertEqual(store.hostsJumping(through: bastion.id), [])
        XCTAssertTrue(changed.isSuperset(of: [bastion.id, db.id, web.id]), "the cleared hosts are pushed as edits")
        XCTAssertFalse(changed.contains(other.id))
        // Stored, too.
        XCTAssertNil(HostStore(directory: directory).host(id: db.id)?.jumpHostID)
        // And the edit is newer than the delete's other records: a later sync keeps it.
        XCTAssertNotNil(store.record(for: db.id)?.host)
    }

    func testCardNoteNamesTheJumpHostOrSaysItIsMissing() {
        let bastion = host("bastion")
        let db = host("db", via: bastion)
        XCTAssertEqual(JumpRouteText.cardNote(for: db, lookup: { $0 == bastion.id ? bastion : nil }), "via bastion")
        XCTAssertEqual(JumpRouteText.cardNote(for: db, lookup: { _ in nil }), "via a missing jump host")
        XCTAssertNil(JumpRouteText.cardNote(for: bastion, lookup: { _ in nil }))
    }

    func testDeleteConfirmationListsTheHostsThatUseIt() {
        XCTAssertEqual(HostListView.list(["db"]), "db")
        XCTAssertEqual(HostListView.list(["db", "web"]), "db and web")
        XCTAssertEqual(HostListView.list(["a", "b", "c"]), "a, b and c")
    }
}

// MARK: - Sync

final class TunnelSyncMergeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testNewFieldsRideInTheRecordAndTheLaterEditWins() {
        let bastion = host("bastion")
        var db = host("db")
        let before = HostRecord(host: db, modified: t0, rank: 1, rankModified: t0)
        db.jumpHostID = bastion.id
        db.forwards = [grafanaForward]
        let after = HostRecord(host: db, modified: t0.addingTimeInterval(5), rank: 1, rankModified: t0)
        XCTAssertEqual(HostMerge.merge(before, after)?.host?.jumpHostID, bastion.id)
        XCTAssertEqual(HostMerge.merge(after, before)?.host?.forwards, [grafanaForward], "both directions agree")

        // Through the wire format and back.
        let decoded = SyncCoding.decode(HostRecord.self, from: SyncCoding.encode(after))
        XCTAssertEqual(decoded, after)
    }

    func testARecordFromAnOlderBuildDecodesAndMerges() throws {
        let json = #"{"v":1,"host":{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","hostname":"old.example.net","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"},"modified":800000000,"rank":2,"rankModified":800000000}"#
        let old = try XCTUnwrap(SyncCoding.decode(HostRecord.self, from: Data(json.utf8)))
        XCTAssertNil(old.host?.jumpHostID)
        XCTAssertEqual(old.host?.forwards, [])
        var mine = try XCTUnwrap(old.host)
        mine.jumpHostID = UUID()
        let edited = HostRecord(host: mine, modified: old.modified.addingTimeInterval(1), rank: 2, rankModified: old.rankModified)
        XCTAssertEqual(HostMerge.merge(old, edited)?.host?.jumpHostID, mine.jumpHostID)
    }

    func testAHostWithoutThemEncodesTheSameBytesAsBefore() {
        // So records written before this change and after it compare equal (no
        // spurious re-uploads or tie-breaks between devices on different builds).
        let plain = host("plain")
        let text = String(decoding: SyncCoding.encode(plain), as: UTF8.self)
        XCTAssertFalse(text.contains("jumpHostID"))
        XCTAssertFalse(text.contains("forwards"))
    }
}

@MainActor
final class TunnelTwoDeviceSyncTests: XCTestCase {
    private var cloud: FakeCloud!
    private var devices: [SyncDevice] = []

    override func setUp() async throws { cloud = FakeCloud() }

    override func tearDown() async throws {
        for device in devices { device.cleanUp() }
        devices = []
    }

    private func makeDevice() -> SyncDevice {
        let device = SyncDevice(store: cloud.device(), time: TestTime())
        devices.append(device)
        device.start()
        return device
    }

    private func exchange() {
        for _ in 0..<5 {
            let changes = cloud.exchange()
            guard changes.contains(where: { $0 != nil }) else { return }
            for (device, change) in zip(devices, changes) {
                if let change { device.sync.handle(change) }
            }
        }
        XCTFail("sync didn't settle")
    }

    func testJumpHostAndForwardsReachTheOtherDevice() throws {
        let a = makeDevice(), b = makeDevice()
        let bastion = host("bastion")
        let db = host("db", via: bastion, forwards: [grafanaForward])
        try a.hosts.save(bastion)
        try a.hosts.save(db)
        exchange()
        XCTAssertEqual(b.hosts.host(id: db.id), db)
        XCTAssertEqual(try JumpRoute.resolve(db, lookup: { b.hosts.host(id: $0) }).map(\.name), ["bastion"])
    }

    func testDeletingTheJumpHostOnOneDeviceClearsItOnTheOther() throws {
        let a = makeDevice(), b = makeDevice()
        let bastion = host("bastion")
        let db = host("db", via: bastion)
        try a.hosts.save(bastion)
        try a.hosts.save(db)
        exchange()
        try a.hosts.delete(id: bastion.id)
        exchange()
        XCTAssertNil(b.hosts.host(id: bastion.id))
        XCTAssertNil(b.hosts.host(id: db.id)?.jumpHostID, "the cleared reference synced too")
    }

    func testAJumpHostThatHasntSyncedYetSaysSoOnConnect() throws {
        let b = makeDevice()
        // db arrived; its jump host didn't (deleted elsewhere by an older build, or not yet synced).
        let db = host("db", via: host("bastion"))
        try b.hosts.save(db)
        XCTAssertThrowsError(try JumpRoute.resolve(db, lookup: { b.hosts.host(id: $0) })) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .missing(host: "db"))
            XCTAssertTrue(error.localizedDescription.contains("isn't on this device"), error.localizedDescription)
        }
    }
}

// MARK: - Editor

final class ForwardRuleInputTests: XCTestCase {
    private func draft(_ kind: PortForward.Kind = .local, local: String, host: String = "localhost", remote: String = "80",
                       label: String = "") -> ForwardRuleInput.Draft {
        var draft = ForwardRuleInput.Draft()
        draft.kind = kind
        draft.localPort = local
        draft.destinationHost = host
        draft.destinationPort = remote
        draft.label = label
        return draft
    }

    func testAGoodLocalRule() throws {
        let rule = try XCTUnwrap(ForwardRuleInput.rule(from: draft(local: "8080", host: " [::1] ", remote: "80", label: " web "), others: []))
        XCTAssertEqual(rule.localPort, 8080)
        XCTAssertEqual(rule.destinationHost, "::1", "trimmed, brackets off")
        XCTAssertEqual(rule.destinationPort, 80)
        XCTAssertEqual(rule.label, "web")
    }

    func testPortsMustBeTCPPorts() {
        for bad in ["0", "65536", "-1", "80a", "８０", ""] {
            XCTAssertNotNil(ForwardRuleInput.problems(draft(local: bad), others: [])[.localPort], bad)
            XCTAssertNotNil(ForwardRuleInput.problems(draft(local: "8080", remote: bad), others: [])[.destinationPort], bad)
        }
        XCTAssertTrue(ForwardRuleInput.problems(draft(local: "65535", remote: "1"), others: []).isEmpty)
    }

    func testDestinationIsNeededForALocalForwardOnly() {
        XCTAssertNotNil(ForwardRuleInput.problems(draft(local: "8080", host: "  "), others: [])[.destinationHost])
        XCTAssertNotNil(ForwardRuleInput.problems(draft(local: "8080", host: "a b"), others: [])[.destinationHost])
        XCTAssertNotNil(ForwardRuleInput.problems(draft(local: "8080", host: "http://x"), others: [])[.destinationHost])
        // A SOCKS proxy has no destination: those fields are ignored.
        XCTAssertTrue(ForwardRuleInput.problems(draft(.dynamic, local: "1080", host: "", remote: ""), others: []).isEmpty)
        let socks = ForwardRuleInput.rule(from: draft(.dynamic, local: "1080", host: "", remote: ""), others: [])
        XCTAssertEqual(socks?.kind, .dynamic)
        XCTAssertEqual(socks?.destinationHost, "")
    }

    func testALocalPortCanBeUsedOnce() {
        let taken = [PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80)]
        XCTAssertEqual(ForwardRuleInput.problems(draft(local: "8080"), others: taken)[.localPort], "Another forward already uses port 8080.")
        XCTAssertNil(ForwardRuleInput.rule(from: draft(local: "8080"), others: taken))
        XCTAssertNotNil(ForwardRuleInput.rule(from: draft(local: "8081"), others: taken))
    }

    func testLowPortsGetANoteNotAProblem() {
        XCTAssertNotNil(ForwardRuleInput.localPortNote(draft(local: "80")))
        XCTAssertNil(ForwardRuleInput.localPortNote(draft(local: "8080")))
        XCTAssertTrue(ForwardRuleInput.problems(draft(local: "80"), others: []).isEmpty)
    }

    func testEditingKeepsTheRulesIdentity() {
        let original = PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80, label: "web")
        var edit = ForwardRuleInput.Draft(original)
        XCTAssertEqual(edit.localPort, "8080")
        XCTAssertEqual(edit.label, "web")
        edit.destinationPort = "8000"
        let saved = ForwardRuleInput.rule(from: edit, id: original.id, others: [])
        XCTAssertEqual(saved?.id, original.id)
        XCTAssertEqual(saved?.destinationPort, 8000)
    }

    func testLabelsAreShort() {
        XCTAssertNotNil(ForwardRuleInput.problems(draft(local: "8080", label: String(repeating: "x", count: 41)), others: [])[.label])
    }
}

/// The jump host picker's choices: never the host itself, never a host that would make a loop.
final class JumpPickerTests: XCTestCase {
    func testPickerExcludesSelfAndCycles() {
        let edge = host("edge")
        let bastion = host("bastion", via: edge)
        let db = host("db", via: bastion)
        let all = [edge, bastion, db]
        XCTAssertFalse(JumpRoute.candidates(for: db, among: all).contains { $0.id == db.id })
        XCTAssertEqual(JumpRoute.candidates(for: edge, among: all), [], "both others already go through edge")
        XCTAssertEqual(JumpRoute.candidates(for: bastion, among: all).map(\.name), ["edge"])
    }

    func testPromptWordsNameTheHop() {
        let db = host("db")
        XCTAssertEqual(JumpRouteText.hop(index: 0, of: 1, target: db), "Jump host for db")
        XCTAssertEqual(JumpRouteText.hop(index: 1, of: 2, target: db), "Jump host 2 of 2, on the way to db")
        XCTAssertEqual(JumpRouteText.target(through: [host("bastion")]), "Reached through bastion")
        XCTAssertEqual(JumpRouteText.target(through: [host("edge"), host("bastion")]), "Reached through edge, then bastion")
        XCTAssertNil(JumpRouteText.target(through: []))
    }
}

// MARK: - Connect path

@MainActor
final class JumpConnectTests: XCTestCase {
    private func connector(hosts: [HostProfile], carriers: FakeCarriers, credentials: InMemoryCredentials = InMemoryCredentials(),
                           asked: @escaping (CredentialRequest) -> CredentialAnswer?) -> HostConnector {
        let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let connector = HostConnector(credentials: credentials, knownHosts: knownHosts, carriers: carriers.connectors,
                                      canSaveSecrets: true, askHostKey: { _ in true }, askSecret: { asked($0) })
        connector.lookupHost = { id in hosts.first { $0.id == id } }
        return connector
    }

    func testAMissingJumpHostFailsBeforeConnectingAndSaysSo() async {
        let carriers = FakeCarriers()
        var db = host("db")
        db.jumpHostID = UUID()
        let connector = connector(hosts: [db], carriers: carriers) { _ in nil }
        do {
            _ = try await connector.connect(db, size: TerminalSize(cols: 80, rows: 24))
            XCTFail("connected through a missing jump host")
        } catch {
            XCTAssertEqual(error as? JumpRoute.Failure, .missing(host: "db"))
            XCTAssertTrue(TerminalSession.describe(error).contains("isn't on this device"), TerminalSession.describe(error))
        }
        XCTAssertTrue(carriers.calls.isEmpty, "nothing was connected")
    }

    func testALoopFailsBeforeConnecting() async {
        let carriers = FakeCarriers()
        var a = host("a")
        let b = host("b", via: a)
        a.jumpHostID = b.id
        let connector = connector(hosts: [a, b], carriers: carriers) { _ in nil }
        do {
            _ = try await connector.connect(a, size: TerminalSize(cols: 80, rows: 24))
            XCTFail("connected round a loop")
        } catch {
            XCTAssertEqual(error as? JumpRoute.Failure, .loop(names: ["a", "b", "a"]))
        }
        XCTAssertTrue(carriers.calls.isEmpty)
    }

    /// The jump host signs in with its own password, asked for with words that name it
    /// as the jump host; a rejected one is asked again, saying why; any other failure on
    /// the hop ends the attempt naming the hop, and the host itself is never tried.
    func testAJumpHostsPasswordIsAskedForItAndAskedAgainWhenRejected() async {
        let carriers = FakeCarriers()
        let bastion = host("bastion")
        let db = host("db", via: bastion)
        var requests: [CredentialRequest] = []
        let connector = connector(hosts: [bastion, db], carriers: carriers) { request in
            requests.append(request)
            return CredentialAnswer(secret: "pw\(requests.count)", save: false)
        }
        let tries = Counter()
        connector.openJump = { hop, credential, _, _ in
            tries.increment()
            guard tries.value == 1 else {
                throw SSHJumpError(hop: hop.displayName, endpoint: "user@bastion.example.net",
                                   error: .connectFailed("Could not connect to bastion.example.net: timed out."))
            }
            XCTAssertEqual(hop.id, bastion.id)
            if case .password(let typed) = credential { XCTAssertEqual(typed, "pw1") } else { XCTFail("\(credential)") }
            throw SSHJumpError(hop: hop.displayName, endpoint: "user@bastion.example.net",
                               error: .authFailed("Permission denied: the server rejected the password for user."))
        }
        do {
            _ = try await connector.connect(db, size: TerminalSize(cols: 80, rows: 24))
            XCTFail("connected")
        } catch let error as SSHJumpError {
            XCTAssertEqual(error.hop, "bastion")
            XCTAssertTrue(TerminalSession.describe(error).hasPrefix("Jump host bastion"), TerminalSession.describe(error))
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.account), ["user@bastion.example.net", "user@bastion.example.net"])
        XCTAssertEqual(requests.map(\.route), ["Jump host for db", "Jump host for db"])
        XCTAssertNil(requests[0].failure)
        XCTAssertNotNil(requests[1].failure, "the second ask says the first was rejected")
        XCTAssertTrue(carriers.calls.isEmpty, "db itself was never tried")
    }

    /// A direct host is untouched: no route words on its prompts.
    func testADirectHostsPromptsCarryNoRoute() async throws {
        let carriers = FakeCarriers()
        let web = host("web")
        var requests: [CredentialRequest] = []
        let connector = connector(hosts: [web], carriers: carriers) { request in
            requests.append(request)
            return CredentialAnswer(secret: "pw", save: false)
        }
        _ = try await connector.connect(web, size: TerminalSize(cols: 80, rows: 24))
        XCTAssertEqual(requests.map(\.route), [nil])
        XCTAssertEqual(carriers.calls.count, 1)
    }

    func testAWrongSecretOnAHopIsRecognisedAsOne() {
        let hop = SSHJumpError(hop: "bastion", endpoint: "u@b", error: .authFailed("Permission denied: the server rejected the password for u."))
        XCTAssertNotNil(AuthFailure.rejectedSecret(hop, kind: .password))
        let other = SSHJumpError(hop: "bastion", endpoint: "u@b", error: .authFailed("The server doesn't accept passwords."))
        XCTAssertNil(AuthFailure.rejectedSecret(other, kind: .password))
        XCTAssertNotNil(AuthFailure.rejectedSecret(TransportError.authFailed("the server rejected the password"), kind: .password))
        XCTAssertNil(AuthFailure.rejectedSecret(TransportError.hostKeyRejected, kind: .password))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

// MARK: - Forwards state model

private final class FakeForwards: ForwardStateSource, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<[ForwardRowState]>.Continuation] = []
    private(set) var refreshes: [Bool] = []
    var current: [ForwardRowState]

    init(_ rows: [ForwardRowState]) { current = rows }

    func rowUpdates() -> AsyncStream<[ForwardRowState]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [ForwardRowState].self)
        lock.withLock { continuations.append(continuation) }
        continuation.yield(current)
        return stream
    }

    func push(_ rows: [ForwardRowState]) {
        current = rows
        lock.withLock { continuations }.forEach { $0.yield(rows) }
    }

    func end() { lock.withLock { continuations }.forEach { $0.finish() } }

    func refresh(rebindAll: Bool) async { lock.withLock { refreshes.append(rebindAll) } }
}

@MainActor
final class ForwardSessionTests: XCTestCase {
    private let web = PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80, label: "web")
    private let socks = PortForward(kind: .dynamic, localPort: 1080)

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    func testRowsFollowTheSourceAndTheSessionLeavesTheRegistryWhenItEnds() async {
        let source = FakeForwards([ForwardRowState(rule: web, state: .starting), ForwardRowState(rule: socks, state: .starting)])
        let registry = ForwardsRegistry(observeLifecycle: false)
        let hostID = UUID()
        let session = ForwardSession(hostID: hostID, hostName: "db", rules: [web, socks], source: source)
        registry.add(session)
        XCTAssertTrue(registry.session(for: hostID) === session)

        source.push([ForwardRowState(rule: web, state: .listening, activeConnections: 1, totalConnections: 3),
                     ForwardRowState(rule: socks, state: .failed("Port 1080 is already in use on this device."))])
        await settle()
        XCTAssertEqual(session.listeningCount, 1)
        XCTAssertFalse(session.allListening)
        XCTAssertEqual(session.summary, "1 of 2 listening")
        XCTAssertEqual(session.rows[0].connectionsText, "1 open, 3 so far")
        XCTAssertEqual(session.activeConnections, 1)

        source.push([ForwardRowState(rule: web, state: .listening), ForwardRowState(rule: socks, state: .listening)])
        await settle()
        XCTAssertTrue(session.allListening)
        XCTAssertEqual(session.summary, "2 forwards listening")

        await registry.refreshAll(rebindAll: true)
        XCTAssertEqual(source.refreshes, [true])

        source.end()
        await settle()
        XCTAssertTrue(session.ended)
        XCTAssertNil(registry.session(for: hostID), "an ended session drops out")
        XCTAssertTrue(registry.sessions.isEmpty)
        await session.refresh(rebindAll: true)
        XCTAssertEqual(source.refreshes, [true], "an ended session isn't refreshed")
    }

    func testRowWordsAndActions() {
        let listening = ForwardRowState(rule: web, state: .listening)
        XCTAssertEqual(listening.address, "localhost:8080")
        XCTAssertEqual(listening.browserURL?.absoluteString, "http://localhost:8080/")
        XCTAssertNil(listening.connectionsText)
        XCTAssertNil(ForwardRowState(rule: socks, state: .listening).browserURL, "a SOCKS proxy isn't a web page")
        XCTAssertNil(ForwardRowState(rule: web, state: .failed("x")).browserURL)
        XCTAssertEqual(ForwardRowState(rule: web, state: .failed("x")).stateText, "Not listening")
    }

    func testCoreStatusesMapToRows() {
        let status = ForwardStatus(rule: web, state: .failed("in use"), activeConnections: 0, totalConnections: 2, lastError: "refused")
        let row = ForwardRowState(status)
        XCTAssertEqual(row.state, .failed("in use"))
        XCTAssertEqual(row.totalConnections, 2)
        XCTAssertEqual(row.lastError, "refused")
        XCTAssertEqual(ForwardRowState(ForwardStatus(rule: web, state: .stopped)).state, .stopped)
    }
}
