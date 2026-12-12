import ClackTransport
import XCTest
@testable import Clack

// Snippets: the store, the merge rules, and two simulated devices syncing them through
// the fake iCloud from SyncTests.swift, alongside hosts (whose own tests are untouched),
// with the snippets' share of the quota.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

private func snip(_ name: String, _ body: String? = nil, pressReturn: Bool = true) -> Snippet {
    Snippet(name: name, body: body ?? name, pressReturn: pressReturn)
}

// MARK: - Store

@MainActor
final class SnippetStoreTests: XCTestCase {
    func testDiskFailureLeavesSavedSnippetIntact() throws {
        let store = SnippetStore(directory: directory)
        let snippet = Snippet(name: "Greeting", body: "echo hello")
        try store.save(snippet)
        let record = store.record(for: snippet.id)
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        XCTAssertThrowsError(try store.delete(id: snippet.id))
        XCTAssertEqual(store.snippets, [snippet])
        XCTAssertEqual(store.record(for: snippet.id), record)
    }

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testANewStoreIsEmpty() {
        XCTAssertEqual(SnippetStore(directory: directory).snippets, [], "a new install has no snippets")
    }

    func testRoundTripKeepsTheUsersOrder() throws {
        let store = SnippetStore(directory: directory)
        let a = snip("a"), b = snip("b", "line one\nline two", pressReturn: false), c = snip("c")
        for s in [a, b, c] { try store.save(s) }
        try store.move(fromOffsets: [2], toOffset: 0)
        XCTAssertEqual(store.snippets.map(\.name), ["c", "a", "b"])
        var edited = a
        edited.body = "echo edited"
        try store.save(edited)
        XCTAssertEqual(store.snippets.map(\.name), ["c", "a", "b"], "an edit keeps its place")
        let reloaded = SnippetStore(directory: directory)
        XCTAssertEqual(reloaded.snippets, store.snippets)
        XCTAssertEqual(reloaded.snippet(id: b.id)?.pressReturn, false)
        XCTAssertEqual(reloaded.snippet(id: b.id)?.body, "line one\nline two")
        XCTAssertEqual(reloaded.snippet(named: "A")?.body, "echo edited")
        for s in store.snippets { XCTAssertEqual(reloaded.record(for: s.id), store.record(for: s.id)) }
        let ranks = reloaded.snippets.map { reloaded.record(for: $0.id)!.rank }
        XCTAssertEqual(ranks, ranks.sorted(), "ranks follow the list")
    }

    func testChangesAreStampedReportedAndDeletesRemembered() throws {
        let store = SnippetStore(directory: directory)
        var reported: [Set<UUID>] = []
        store.onLocalChange = { reported.append($0) }
        let a = snip("a"), b = snip("b"), c = snip("c")
        for s in [a, b, c] { try store.save(s) }
        XCTAssertEqual(reported.last, [c.id])
        try store.move(fromOffsets: [2], toOffset: 1)
        XCTAssertEqual(reported.last, [c.id], "a move reports only the snippet that moved")
        try store.delete(id: b.id)
        XCTAssertEqual(reported.last, [b.id])
        XCTAssertEqual(store.record(for: b.id)?.isDeleted, true)
        try store.delete(id: b.id)
        XCTAssertEqual(reported.count, 5, "deleting what isn't there does nothing")
        let reloaded = SnippetStore(directory: directory)
        XCTAssertEqual(reloaded.snippets.map(\.name), ["a", "c"])
        XCTAssertEqual(reloaded.record(for: b.id)?.isDeleted, true, "the delete is remembered for sync")
        XCTAssertEqual(reloaded.recordIDs, [a.id, b.id, c.id])
    }

    func testTombstonesArePurgedAfterTheirLifetime() throws {
        let store = SnippetStore(directory: directory)
        let a = snip("a")
        try store.save(a)
        try store.delete(id: a.id)
        XCTAssertEqual(store.purgeTombstones(now: Date()), [])
        XCTAssertEqual(store.purgeTombstones(now: Date().addingTimeInterval(SyncRules.tombstoneLifetime + 60)), [a.id])
        XCTAssertNil(store.record(for: a.id))
    }
}

// MARK: - Merge rules

final class SnippetMergeTests: XCTestCase {
    private let a = snip("a", "ls")

    private func live(_ snippet: Snippet, _ modified: TimeInterval, rank: Double = 0, ranked: TimeInterval = 0) -> SnippetRecord {
        SnippetRecord(snippet: snippet, modified: at(modified), rank: rank, rankModified: at(ranked))
    }

    func testLaterEditWinsEitherWay() {
        var edited = a
        edited.body = "ls -la"
        XCTAssertEqual(SnippetMerge.merge(live(a, 1), live(edited, 2))?.snippet, edited)
        XCTAssertEqual(SnippetMerge.merge(live(edited, 2), live(a, 1))?.snippet, edited)
        XCTAssertEqual(SnippetMerge.merge(nil, live(a, 1)), live(a, 1))
        XCTAssertEqual(SnippetMerge.merge(live(a, 1), nil), live(a, 1))
    }

    func testDeletesAndEditsOrderedByTime() {
        XCTAssertTrue(SnippetMerge.merge(live(a, 1), .tombstone(at: at(2)))!.isDeleted)
        XCTAssertEqual(SnippetMerge.merge(live(a, 3), .tombstone(at: at(2)))?.snippet, a, "an edit after a delete brings it back")
        XCTAssertTrue(SnippetMerge.merge(live(a, 1), .tombstone(at: at(1)))!.isDeleted, "a tie goes to the delete")
        var b = a
        b.pressReturn = false
        XCTAssertEqual(SnippetMerge.merge(live(a, 1), live(b, 1)), SnippetMerge.merge(live(b, 1), live(a, 1)),
                       "two edits at the same instant settle the same way everywhere")
    }

    func testOrderAndContentMergeSeparately() {
        var edited = a
        edited.name = "list"
        let merged = SnippetMerge.merge(live(edited, 5, rank: 0, ranked: 1), live(a, 1, rank: 7, ranked: 6))!
        XCTAssertEqual(merged.snippet, edited)
        XCTAssertEqual(merged.rank, 7)
        XCTAssertTrue(SnippetMerge.merge(.tombstone(at: at(2)), live(a, 1, rank: 3, ranked: 9))!.isDeleted,
                      "a reorder never brings back a deleted snippet")
    }

    func testNewerFormatsAreLeftAlone() {
        var record = live(a, 1)
        record.v = SyncRules.recordVersion + 1
        XCTAssertTrue(SyncCoding.isForeign(SnippetRecord.self, SyncCoding.encode(record)))
    }
}

// MARK: - Two devices

/// One simulated device with snippets: its own files, defaults, clock and CloudSync.
@MainActor
private final class SnippetDevice {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "clack-snippet-sync-test-" + UUID().uuidString
    let defaults: UserDefaults
    let store: FakeDeviceStore
    let hosts: HostStore
    let snippets: SnippetStore
    let sync: CloudSync

    init(store: FakeDeviceStore, time: TestTime) {
        defaults = UserDefaults(suiteName: suite)!
        self.store = store
        let clock = SyncClock(wall: { time.now })
        hosts = HostStore(directory: directory, clock: clock)
        snippets = SnippetStore(directory: directory, clock: clock)
        sync = CloudSync(store: store, hosts: hosts, knownHosts: KnownHostsStore(directory: directory, clock: clock),
                         snippets: snippets,
                         settings: UserDefaultsSettings(defaults: defaults, domain: suite),
                         prefs: defaults, credentials: nil, isAvailable: { true })
    }

    func start() { sync.start(observeSystem: false) }
    var names: [String] { snippets.snippets.map(\.name) }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
final class SnippetSyncTests: XCTestCase {
    private var cloud: FakeCloud!
    private var devices: [SnippetDevice] = []
    private var time = TestTime()

    override func setUp() async throws {
        cloud = FakeCloud()
        time = TestTime()
    }

    override func tearDown() async throws {
        for device in devices { device.cleanUp() }
        devices = []
    }

    private func makeDevice(start: Bool = true) -> SnippetDevice {
        let device = SnippetDevice(store: cloud.device(), time: time)
        devices.append(device)
        if start { device.start() }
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

    private func snippetKeys(_ values: [String: Data]) -> [String] {
        values.keys.filter { $0.hasPrefix(SyncKeys.snippetPrefix) }
    }

    func testAddsOnTwoDevicesBothArriveInTheSameOrder() throws {
        let a = makeDevice(), b = makeDevice()
        try a.snippets.save(snip("one", "df -h"))
        try b.snippets.save(snip("two", "git status\ngit log", pressReturn: false))
        exchange()
        XCTAssertEqual(Set(a.names), ["one", "two"])
        XCTAssertEqual(a.names, b.names)
        XCTAssertEqual(a.snippets.snippets, b.snippets.snippets, "body and Return switch come across")
        XCTAssertEqual(snippetKeys(cloud.values).count, 2, "one key per snippet")
    }

    func testEditMoveAndDeleteReachTheOtherDevice() throws {
        let a = makeDevice(), b = makeDevice()
        let items = ["one", "two", "three"].map { snip($0) }
        for s in items { try a.snippets.save(s) }
        exchange()
        XCTAssertEqual(b.names, ["one", "two", "three"])
        // A moves one while B edits another: both survive.
        try a.snippets.move(fromOffsets: [2], toOffset: 0)
        var two = items[1]
        two.body = "echo changed"
        try b.snippets.save(two)
        exchange()
        XCTAssertEqual(a.names, ["three", "one", "two"])
        XCTAssertEqual(b.names, ["three", "one", "two"])
        XCTAssertEqual(a.snippets.snippet(id: two.id)?.body, "echo changed")
        // B deletes; A loses it, and the tombstone stays in iCloud.
        try b.snippets.delete(id: items[0].id)
        exchange()
        XCTAssertEqual(a.names, ["three", "two"])
        let stored = SyncCoding.decode(SnippetRecord.self, from: cloud.values[SyncKeys.snippet(items[0].id)])
        XCTAssertEqual(stored?.isDeleted, true)
    }

    func testAnEditAfterADeleteElsewhereBringsItBack() throws {
        let a = makeDevice(), b = makeDevice()
        var s = snip("keep me")
        try a.snippets.save(s)
        exchange()
        try a.snippets.delete(id: s.id)
        time.advance(1)
        s.body = "edited later"
        try b.snippets.save(s)
        exchange()
        XCTAssertEqual(a.snippets.snippet(id: s.id)?.body, "edited later")
        XCTAssertEqual(b.snippets.snippet(id: s.id)?.body, "edited later")
    }

    func testFirstJoinPutsTheNewDevicesSnippetsAfter() throws {
        let a = makeDevice()
        try a.snippets.save(snip("a1"))
        try a.snippets.save(snip("a2"))
        exchange()
        let b = makeDevice(start: false)
        try b.snippets.save(snip("b1"))
        try b.snippets.save(snip("b2"))
        _ = cloud.exchange()
        b.start()
        exchange()
        XCTAssertEqual(b.names, ["a1", "a2", "b1", "b2"])
        XCTAssertEqual(a.names, ["a1", "a2", "b1", "b2"])
    }

    func testTombstonesExpire() throws {
        let a = makeDevice()
        let gone = snip("gone")
        try a.snippets.save(gone)
        try a.snippets.delete(id: gone.id)
        exchange()
        XCTAssertNotNil(cloud.values[SyncKeys.snippet(gone.id)])
        time.advance(SyncRules.tombstoneLifetime + 60)
        a.sync.mergeAll()
        exchange()
        XCTAssertNil(cloud.values[SyncKeys.snippet(gone.id)])
        XCTAssertNil(a.snippets.record(for: gone.id))
    }

    func testTheSyncSwitchCoversSnippets() throws {
        let a = makeDevice(), b = makeDevice()
        b.sync.setEnabled(false)
        try a.snippets.save(snip("from a"))
        try b.snippets.save(snip("from b"))
        exchange()
        XCTAssertEqual(b.names, ["from b"], "nothing pulled while off")
        XCTAssertEqual(a.names, ["from a"], "nothing pushed while off")
        b.sync.setEnabled(true)
        exchange()
        XCTAssertEqual(Set(a.names), ["from a", "from b"])
        XCTAssertEqual(a.names, b.names)
    }

    func testHostsAndSnippetsSyncSideBySide() throws {
        let a = makeDevice(), b = makeDevice()
        try a.hosts.save(HostProfile(name: "nas", hostname: "nas.example.net", username: "u", auth: .password))
        try a.snippets.save(snip("nas"))
        exchange()
        XCTAssertEqual(b.hosts.hosts.map(\.name), ["nas"])
        XCTAssertEqual(b.names, ["nas"])
        XCTAssertNotEqual(b.hosts.hosts[0].id, b.snippets.snippets[0].id)
    }

    func testANewerFormatSnippetIsNotTakenOrOverwritten() throws {
        let a = makeDevice()
        var s = snip("future")
        var record = SnippetRecord(snippet: s, modified: Date(), rank: 0, rankModified: Date())
        record.v = SyncRules.recordVersion + 1
        let data = SyncCoding.encode(record)
        a.store.set(data, forKey: SyncKeys.snippet(s.id))
        a.sync.mergeAll()
        XCTAssertNil(a.snippets.snippet(id: s.id))
        s.body = "edited here"
        try a.snippets.save(s)
        XCTAssertEqual(a.store.data(forKey: SyncKeys.snippet(s.id)), data)
    }

    // MARK: Quota

    /// Snippets that fill their share stay on the device; hosts still sync.
    func testSnippetsCanNeverCrowdOutHosts() throws {
        let a = makeDevice()
        let big = String(repeating: "x", count: SnippetLimits.maxBodyBytes)
        // Enough full-size snippets to more than fill the snippets' share.
        let count = CloudLimits.snippetByteBudget / SnippetLimits.maxBodyBytes + 5
        for index in 0..<count { try a.snippets.save(snip("s\(index)", big)) }
        let usage = a.store.allData().filter { $0.key.hasPrefix(SyncKeys.snippetPrefix) }
            .reduce(0) { $0 + CloudLimits.cost(key: $1.key, value: $1.value) }
        XCTAssertLessThanOrEqual(usage, CloudLimits.snippetByteBudget)
        XCTAssertLessThan(snippetKeys(a.store.allData()).count, count)
        XCTAssertEqual(a.names.count, count, "all of them kept on the device")
        guard case .full(let left) = a.sync.status else { return XCTFail("\(a.sync.status)") }
        XCTAssertEqual(left, count - snippetKeys(a.store.allData()).count)
        // A host still goes up.
        let host = HostProfile(name: "after", hostname: "after.example.net", username: "u", auth: .password)
        try a.hosts.save(host)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(host.id)))
        // Deleting snippets makes room for the ones left behind (on the next full merge).
        for snippet in a.snippets.snippets.prefix(10) { try a.snippets.delete(id: snippet.id) }
        a.sync.mergeAll()
        XCTAssertEqual(snippetKeys(a.store.allData()).count, count, "every snippet or its tombstone is up")
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testTheSnippetKeyBudgetIsKept() throws {
        let a = makeDevice()
        for index in 0..<(CloudLimits.snippetKeyBudget + 3) { try a.snippets.save(snip("k\(index)", "echo \(index)")) }
        XCTAssertEqual(snippetKeys(a.store.allData()).count, CloudLimits.snippetKeyBudget)
        XCTAssertEqual(a.sync.status, .full(count: 3))
    }

    func testRoomForSnippetsComesFromSnippetDeletesNotHostOnes() throws {
        let a = makeDevice()
        let host = HostProfile(name: "old", hostname: "old.example.net", username: "u", auth: .password)
        try a.hosts.save(host)
        try a.hosts.delete(id: host.id)
        for index in 0..<CloudLimits.snippetKeyBudget { try a.snippets.save(snip("k\(index)", "echo \(index)")) }
        // Every key the snippets may use is taken; one of them becomes a tombstone.
        let first = a.snippets.snippets[0]
        try a.snippets.delete(id: first.id)
        let tombstone = a.store.data(forKey: SyncKeys.snippet(first.id))
        XCTAssertEqual(SyncCoding.decode(SnippetRecord.self, from: tombstone)?.isDeleted, true)
        let next = snip("one more")
        try a.snippets.save(next)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.snippet(next.id)), "written")
        XCTAssertNil(a.store.data(forKey: SyncKeys.snippet(first.id)), "in place of the snippet's tombstone")
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(host.id)), "the host's tombstone stays")
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testAnOversizedSnippetStaysLocalAndDoesntStopTheRest() throws {
        let a = makeDevice()
        // Past the editor's cap and the per-record limit (the store itself doesn't refuse it).
        var huge = snip("huge", String(repeating: "z", count: CloudLimits.maxRecordBytes))
        try a.snippets.save(huge)
        XCTAssertNil(a.store.data(forKey: SyncKeys.snippet(huge.id)))
        XCTAssertEqual(a.sync.status, .full(count: 1))
        let small = snip("small", "uptime")
        try a.snippets.save(small)
        let host = HostProfile(name: "h", hostname: "h.example.net", username: "u", auth: .password)
        try a.hosts.save(host)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.snippet(small.id)))
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(host.id)))
        huge.body = "uptime"
        try a.snippets.save(huge)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.snippet(huge.id)))
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testAQuotaReportDropsSnippetDeletesToo() throws {
        let a = makeDevice()
        let s = snip("x")
        try a.snippets.save(s)
        try a.snippets.delete(id: s.id)
        exchange()
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.snippet(s.id)))
        a.sync.handle(CloudChange(reason: .quotaViolation, keys: []))
        XCTAssertNil(a.store.data(forKey: SyncKeys.snippet(s.id)))
    }

    /// The app's own setup without a snippet store (and the existing sync tests): no
    /// snippet is touched, and one already in the store is left alone.
    func testSyncWithoutASnippetStoreLeavesSnippetsAlone() throws {
        let store = InMemoryCloudStore()
        let foreign = SnippetRecord(snippet: snip("elsewhere"), modified: t0, rank: 0, rankModified: t0)
        store.set(SyncCoding.encode(foreign), forKey: SyncKeys.snippet(foreign.snippet!.id))
        let device = SyncDevice(store: store)
        defer { device.cleanUp() }
        device.start()
        try device.hosts.save(HostProfile(name: "h", hostname: "h.example.net", username: "u", auth: .password))
        XCTAssertEqual(store.data(forKey: SyncKeys.snippet(foreign.snippet!.id)), SyncCoding.encode(foreign))
        if case .synced = device.sync.status {} else { XCTFail("\(device.sync.status)") }
    }
}
