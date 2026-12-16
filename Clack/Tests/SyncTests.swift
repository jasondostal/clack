import ClackTransport
import Combine
import XCTest
@testable import Clack
@testable import ClackRex

// iCloud sync: the merge rules on their own, then whole devices (HostStore,
// KnownHostsStore, settings, CloudSync) exchanging changes through a fake iCloud.
// Nothing here touches the real iCloud store.

/// Wall time that tests can move forward (tombstone expiry).
final class TestTime: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    func advance(_ seconds: TimeInterval) { lock.withLock { offset += seconds } }
    var now: Date { lock.withLock { Date().addingTimeInterval(offset) } }
}

/// iCloud as two devices see it: each device has its own cached copy of the store;
/// `FakeCloud.exchange()` uploads every device's pending writes (per key, last upload
/// wins, as with the real store) and then delivers the result to every device with a
/// change notification listing the keys that changed for it.
final class FakeCloud {
    private(set) var values: [String: Data] = [:]
    var devices: [FakeDeviceStore] = []

    func device() -> FakeDeviceStore {
        let device = FakeDeviceStore()
        devices.append(device)
        return device
    }

    /// Returns the change each device was told about (nil: nothing changed for it).
    @discardableResult
    func exchange() -> [CloudChange?] {
        for device in devices {
            for (key, value) in device.takePending() { values[key] = value }
        }
        return devices.map { device in
            let changed = device.replaceCache(with: values)
            return changed.isEmpty ? nil : CloudChange(reason: .serverChange, keys: changed)
        }
    }
}

final class FakeDeviceStore: CloudKeyValueStore, @unchecked Sendable {
    private var cache: [String: Data] = [:]
    private var pending: [(String, Data?)] = []
    private(set) var synchronizeCount = 0

    func data(forKey key: String) -> Data? { cache[key] }
    func set(_ data: Data, forKey key: String) { cache[key] = data; pending.append((key, data)) }
    func removeObject(forKey key: String) { cache[key] = nil; pending.append((key, nil)) }
    func allData() -> [String: Data] { cache }
    func synchronize() -> Bool { synchronizeCount += 1; return true }
    func observeExternalChanges(_ handler: @escaping @Sendable (CloudChange) -> Void) {}

    func takePending() -> [(String, Data?)] { defer { pending = [] }; return pending }

    func replaceCache(with values: [String: Data]) -> [String] {
        let keys = Set(cache.keys).union(values.keys).filter { cache[$0] != values[$0] }
        cache = values
        return keys.sorted()
    }
}

/// One simulated device: its own files, defaults, clock and CloudSync.
@MainActor
final class SyncDevice {
    let directory: URL
    let defaults: UserDefaults
    let suite: String
    let store: CloudKeyValueStore
    let hosts: HostStore
    let knownHosts: KnownHostsStore
    let sync: CloudSync
    var available = true
    var remoteDeletes: [UUID] = []

    init(store: CloudKeyValueStore, time: TestTime = TestTime(), directory: URL? = nil, prefsSuite: String? = nil) {
        self.directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        suite = prefsSuite ?? "clack-sync-test-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        self.store = store
        let clock = SyncClock(wall: { time.now })
        hosts = HostStore(directory: self.directory, clock: clock)
        knownHosts = KnownHostsStore(directory: self.directory, clock: clock)
        weak var box: SyncDevice?
        sync = CloudSync(store: store, hosts: hosts, knownHosts: knownHosts,
                         settings: UserDefaultsSettings(defaults: defaults, domain: suite),
                         prefs: defaults, credentials: nil, isAvailable: { box?.available ?? true })
        box = self
        sync.onRemoteHostDelete = { [weak self] id in self?.remoteDeletes.append(id) }
    }

    func start() { sync.start(observeSystem: false) }

    func setSetting(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        sync.settingsChangedLocally()
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    var names: [String] { hosts.hosts.map(\.name) }
}

private func host(_ name: String, port: Int = 22) -> HostProfile {
    HostProfile(name: name, hostname: name + ".example.net", port: port, username: "user", auth: .password)
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

// MARK: - Rules

final class HostMergeTests: XCTestCase {
    private let a = host("a")

    private func live(_ host: HostProfile, _ modified: TimeInterval, rank: Double = 0, ranked: TimeInterval = 0) -> HostRecord {
        HostRecord(host: host, modified: at(modified), rank: rank, rankModified: at(ranked))
    }

    func testLaterEditWins() {
        var edited = a
        edited.port = 2222
        XCTAssertEqual(HostMerge.merge(live(a, 1), live(edited, 2))?.host, edited)
        XCTAssertEqual(HostMerge.merge(live(edited, 2), live(a, 1))?.host, edited, "order of arguments doesn't matter")
    }

    func testDeleteAfterEditRemovesAndEditAfterDeleteRestores() {
        XCTAssertTrue(HostMerge.merge(live(a, 1), .tombstone(at: at(2)))!.isDeleted)
        XCTAssertEqual(HostMerge.merge(live(a, 3), .tombstone(at: at(2)))?.host, a)
    }

    func testSameInstantDeleteWinsAndEditsBreakTiesTheSameWayEverywhere() {
        XCTAssertTrue(HostMerge.merge(live(a, 1), .tombstone(at: at(1)))!.isDeleted)
        var b = a
        b.username = "other"
        XCTAssertEqual(HostMerge.merge(live(a, 1), live(b, 1)), HostMerge.merge(live(b, 1), live(a, 1)))
    }

    func testOrderAndContentMergeSeparately() {
        // Device 1 edited the host; device 2 moved it later.
        var edited = a
        edited.startupCommand = "tmux"
        let merged = HostMerge.merge(live(edited, 5, rank: 0, ranked: 1), live(a, 1, rank: 7, ranked: 6))!
        XCTAssertEqual(merged.host, edited)
        XCTAssertEqual(merged.rank, 7)
    }

    func testAReorderNeverBringsBackADeletedHost() {
        XCTAssertTrue(HostMerge.merge(.tombstone(at: at(2)), live(a, 1, rank: 3, ranked: 9))!.isDeleted)
    }
}

final class HostRanksTests: XCTestCase {
    private let ids = (0..<5).map { _ in UUID() }

    func testNewListIsNumberedInOrder() {
        var ranks: [UUID: Double] = [:]
        XCTAssertEqual(HostRanks.repair(order: ids, ranks: &ranks), Set(ids))
        XCTAssertEqual(ids.map { ranks[$0]! }, [0, 1, 2, 3, 4])
    }

    func testAMoveChangesOnlyTheMovedHost() {
        var ranks = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, Double($0)) })
        var order = ids
        order.move(fromOffsets: [0], toOffset: 3)   // first host to between the 3rd and 4th
        XCTAssertEqual(HostRanks.repair(order: order, ranks: &ranks), [ids[0]])
        XCTAssertEqual(ranks[ids[0]], 2.5)
        let sorted = order.sorted { ranks[$0]! < ranks[$1]! }
        XCTAssertEqual(sorted, order)
    }

    func testInsertGoesBetweenItsNeighbours() {
        var ranks = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, Double($0)) })
        let new = UUID()
        var order = ids
        order.insert(new, at: 2)
        XCTAssertEqual(HostRanks.repair(order: order, ranks: &ranks), [new])
        XCTAssertEqual(ranks[new], 1.5)
    }

    func testMakesRoomWhenTheGapRunsOut() {
        // Squeezing a host between two closer than the minimum gap moves a neighbour.
        var tight: [UUID: Double] = [ids[0]: 0, ids[1]: 1e-7]
        let changed = HostRanks.repair(order: [ids[0], ids[3], ids[1]], ranks: &tight)
        XCTAssertEqual([ids[0], ids[3], ids[1]].map { tight[$0]! }, [0, 1, 2])
        XCTAssertEqual(changed, [ids[3], ids[1]], "the one at 0 keeps its rank")
        // Equal ranks (two devices' hosts that tied) are separated.
        var tied: [UUID: Double] = [ids[0]: 1, ids[1]: 1, ids[2]: 1]
        _ = HostRanks.repair(order: [ids[0], ids[1], ids[2]], ranks: &tied)
        let values = [ids[0], ids[1], ids[2]].map { tied[$0]! }
        XCTAssertEqual(values, values.sorted())
        XCTAssertEqual(Set(values).count, 3)
    }

    func testManyMovesStayOrdered() {
        var ranks: [UUID: Double] = [:]
        var order = ids
        _ = HostRanks.repair(order: order, ranks: &ranks)
        for step in 0..<200 {
            let from = step % order.count
            let to = (step * 7 + 3) % (order.count + 1)
            order.move(fromOffsets: [from], toOffset: to)
            let changed = HostRanks.repair(order: order, ranks: &ranks)
            XCTAssertLessThanOrEqual(changed.count, order.count)
            let values = order.map { ranks[$0]! }
            for (x, y) in zip(values, values.dropFirst()) { XCTAssertLessThan(x, y) }
        }
    }
}

final class PinMergeTests: XCTestCase {
    private let old = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:old")
    private let new = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:new")

    private func pin(_ key: HostKey?, _ modified: TimeInterval) -> PinRecord {
        PinRecord(entry: "h.example.net", key: key, modified: at(modified))
    }

    func testUnionAdoptsAPinThisDeviceDoesNotHave() {
        XCTAssertEqual(PinMerge.resolve(local: nil, remote: pin(new, 1)), .init(local: pin(new, 1), push: nil))
        XCTAssertEqual(PinMerge.resolve(local: pin(old, 1), remote: nil), .init(local: pin(old, 1), push: pin(old, 1)))
    }

    func testADifferentRemoteKeyNeverReplacesTheLocalOne() {
        // Even when the remote key is newer (another device accepted a changed key).
        let outcome = PinMerge.resolve(local: pin(old, 1), remote: pin(new, 9))
        XCTAssertEqual(outcome.local, pin(old, 1))
        XCTAssertNil(outcome.push, "and the store keeps the newer key")
        // Newer here: this device's key goes up for devices without a pin.
        XCTAssertEqual(PinMerge.resolve(local: pin(new, 9), remote: pin(old, 1)), .init(local: pin(new, 9), push: pin(new, 9)))
    }

    func testANewerRemoteForgetIsHonouredAnOlderOneIsNot() {
        XCTAssertEqual(PinMerge.resolve(local: pin(old, 1), remote: pin(nil, 2)), .init(local: nil, push: nil))
        XCTAssertEqual(PinMerge.resolve(local: pin(old, 3), remote: pin(nil, 2)), .init(local: pin(old, 3), push: pin(old, 3)))
    }

    func testAForgetHereVersusAPinElsewhere() {
        XCTAssertEqual(PinMerge.resolve(local: pin(nil, 1), remote: pin(new, 2)), .init(local: pin(new, 2), push: nil))
        XCTAssertEqual(PinMerge.resolve(local: pin(nil, 3), remote: pin(new, 2)), .init(local: pin(nil, 3), push: pin(nil, 3)))
        XCTAssertEqual(PinMerge.resolve(local: nil, remote: pin(nil, 2)), .init(local: nil, push: nil))
        // A forget the store has no record of isn't written (nothing to overwrite; and
        // it may have been dropped to make room).
        XCTAssertEqual(PinMerge.resolve(local: pin(nil, 3), remote: nil), .init(local: pin(nil, 3), push: nil))
    }
}

final class SyncRecordTests: XCTestCase {
    func testSettingsAreLastWriterWinsWithAStableTie() {
        let a = SettingRecord(value: .string("a"), modified: at(1))
        let b = SettingRecord(value: .string("b"), modified: at(2))
        XCTAssertEqual(SettingMerge.merge(a, b), b)
        XCTAssertEqual(SettingMerge.merge(b, a), b)
        let tie = SettingRecord(value: .string("c"), modified: at(1))
        XCTAssertEqual(SettingMerge.merge(a, tie), SettingMerge.merge(tie, a))
    }

    func testKeysFitTheStoreLimit() {
        let longest = String(repeating: "x", count: 253)
        XCTAssertLessThanOrEqual(SyncKeys.pin("[\(longest)]:65535").utf8.count, CloudLimits.maxKeyBytes)
        XCTAssertLessThanOrEqual(SyncKeys.host(UUID()).utf8.count, CloudLimits.maxKeyBytes)
        for setting in SyncedSettings.all {
            XCTAssertLessThanOrEqual(SyncKeys.setting(setting.key).utf8.count, CloudLimits.maxKeyBytes)
        }
        XCTAssertEqual(SyncKeys.hostID(SyncKeys.host(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!)),
                       UUID(uuidString: "00000000-0000-0000-0000-00000000000A"))
    }

    func testRecordSizeBudget() {
        // A typical host, and one with every field long, against the per-record cap.
        var big = HostProfile(name: String(repeating: "n", count: 200), hostname: String(repeating: "h", count: 253),
                              port: 65535, username: String(repeating: "u", count: 64), auth: .key(id: UUID()),
                              startupCommand: String(repeating: "c", count: 1000), carrier: .mosh)
        let typical = SyncCoding.encode(HostRecord(host: host("build"), modified: t0, rank: 3, rankModified: t0))
        XCTAssertLessThan(typical.count, 400)
        let large = SyncCoding.encode(HostRecord(host: big, modified: t0, rank: 3, rankModified: t0))
        XCTAssertLessThan(large.count, CloudLimits.maxRecordBytes)
        big.startupCommand = String(repeating: "c", count: CloudLimits.maxRecordBytes)
        XCTAssertGreaterThan(SyncCoding.encode(HostRecord(host: big, modified: t0, rank: 3, rankModified: t0)).count,
                             CloudLimits.maxRecordBytes)
        let pin = SyncCoding.encode(PinRecord(entry: "[build.example.net]:2222",
                                              key: HostKey(algorithm: "ecdsa-sha2-nistp256",
                                                           fingerprint: "SHA256:" + String(repeating: "A", count: 43)),
                                              modified: t0))
        XCTAssertLessThan(pin.count, 250)
    }

    func testNewerFormatsAreLeftAlone() {
        var record = HostRecord(host: host("a"), modified: t0, rank: 0, rankModified: t0)
        record.v = SyncRules.recordVersion + 1
        let data = SyncCoding.encode(record)
        XCTAssertNil(SyncCoding.decode(HostRecord.self, from: data))
        XCTAssertTrue(SyncCoding.isForeign(HostRecord.self, data))
        XCTAssertTrue(SyncCoding.isForeign(HostRecord.self, Data("garbage".utf8)))
        XCTAssertFalse(SyncCoding.isForeign(HostRecord.self, nil))
    }

    func testClockNeverRunsBehindWhatItHasSeen() {
        let clock = SyncClock(wall: { t0 })
        let first = clock.tick()
        XCTAssertGreaterThan(clock.tick(), first)
        clock.observe(at(3600))   // another device's clock runs an hour ahead
        XCTAssertGreaterThan(clock.tick(), at(3600))
    }
}

// MARK: - Stores

final class SyncStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testHostsSavedBeforeSyncLoadAndRankInOrder() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hosts = [host("a"), host("b"), host("c")]
        struct V1: Encodable { var version = 1; var hosts: [HostProfile] }
        try JSONEncoder().encode(V1(hosts: hosts)).write(to: directory.appendingPathComponent("hosts.json"))
        let store = HostStore(directory: directory)
        XCTAssertEqual(store.hosts, hosts)
        XCTAssertEqual(hosts.map { store.record(for: $0.id)!.rank }, [0, 1, 2])
        XCTAssertEqual(store.record(for: hosts[0].id)?.modified, .distantPast)
    }

    @MainActor
    func testLocalChangesAreStampedAndReported() throws {
        let store = HostStore(directory: directory)
        var reported: [Set<UUID>] = []
        store.onLocalChange = { reported.append($0) }
        let a = host("a"), b = host("b")
        try store.save(a)
        try store.save(b)
        try store.move(fromOffsets: [1], toOffset: 0)
        XCTAssertEqual(reported.last, [b.id], "a move reports only the host that moved")
        try store.delete(id: a.id)
        XCTAssertEqual(reported.last, [a.id])
        XCTAssertEqual(store.record(for: a.id)?.isDeleted, true)
        // The bookkeeping survives a relaunch.
        let reloaded = HostStore(directory: directory)
        XCTAssertEqual(reloaded.hosts, [b])
        XCTAssertEqual(reloaded.record(for: a.id)?.isDeleted, true)
        XCTAssertEqual(reloaded.record(for: b.id), store.record(for: b.id))
    }

    func testKnownHostsSavedBeforeSyncStillLoad() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaaa")
        try JSONEncoder().encode(["h.example.net": key, "[g.example.net]:2222": key])
            .write(to: directory.appendingPathComponent("known_hosts.json"))
        let store = KnownHostsStore(directory: directory)
        XCTAssertEqual(store.key(hostname: "h.example.net", port: 22), key)
        XCTAssertEqual(store.key(hostname: "g.example.net", port: 2222), key)
        XCTAssertEqual(store.record(for: "h.example.net")?.modified, .distantPast)
        try store.forget(hostname: "h.example.net", port: 22)
        let reloaded = KnownHostsStore(directory: directory)
        XCTAssertNil(reloaded.key(hostname: "h.example.net", port: 22))
        XCTAssertEqual(reloaded.record(for: "h.example.net")?.isForgotten, true, "the forget is remembered for sync")
    }

    func testSettingsReadTheSavedValueNotALaunchArgument() {
        let suite = "clack-settings-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = UserDefaultsSettings(defaults: defaults, domain: suite)
        // Registered (like the argument domain): visible to the app, not saved. The
        // registration domain is process-wide, so a key nothing else reads.
        let key = "clackSyncTestRegistered"
        defaults.register(defaults: [key: "b"])
        XCTAssertEqual(defaults.string(forKey: key), "b")
        XCTAssertNil(backend.savedValue(forKey: key))
        backend.save("a", forKey: key)
        XCTAssertEqual(backend.savedValue(forKey: key) as? String, "a")
    }

    @MainActor
    func testThemeFollowsASavedChange() async {
        let suite = "clack-theme-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        XCTAssertEqual(theme.palette.name, "a")
        let changed = expectation(description: "palette follows")
        let watch = theme.$palette.dropFirst().sink { if $0.name == "b" { changed.fulfill() } }
        defaults.set("b", forKey: AppSettings.paletteKey)
        await fulfillment(of: [changed], timeout: 2)
        watch.cancel()
        XCTAssertEqual(theme.palette.name, "b")
        theme.select(Palette.named("a"))   // leave the shared selection as it was
    }
}

// MARK: - Two devices

@MainActor
final class TwoDeviceSyncTests: XCTestCase {
    private var cloud: FakeCloud!
    private var devices: [SyncDevice] = []

    override func setUp() async throws {
        cloud = FakeCloud()
    }

    override func tearDown() async throws {
        for device in devices { device.cleanUp() }
        devices = []
    }

    private func makeDevice(start: Bool = true, time: TestTime = TestTime()) -> SyncDevice {
        let device = SyncDevice(store: cloud.device(), time: time)
        devices.append(device)
        if start { device.start() }
        return device
    }

    /// Uploads, downloads, and lets each device handle its notification; repeated
    /// until nothing changes (a merge can push in answer to a pull).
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

    func testConcurrentAddsOnTwoDevicesBothSurvive() throws {
        let a = makeDevice(), b = makeDevice()
        try a.hosts.save(host("one"))
        try b.hosts.save(host("two"))
        exchange()
        XCTAssertEqual(Set(a.names), ["one", "two"])
        XCTAssertEqual(a.names, b.names, "same order on both")
        XCTAssertEqual(cloud.values.keys.filter { $0.hasPrefix(SyncKeys.hostPrefix) }.count, 2, "one key per host")
    }

    func testRexProfileSyncsAlongsideSSHAndMoshButActivityStaysLocal() throws {
        let a = makeDevice(), b = makeDevice()
        var project = host("project")
        project.carrier = .rex
        var roaming = host("roaming")
        roaming.carrier = .mosh
        let profiles = [host("shell"), project, roaming]
        for profile in profiles { try a.hosts.save(profile) }
        let pane = RexPane(sessionID: "session:" + UUID().uuidString, session: "private", window: "Editor",
                           id: "block:" + UUID().uuidString, label: "review")
        let activity = HostActivityStore(directory: a.directory)
        activity.markConnected(project.id, rexPane: pane)
        exchange()
        XCTAssertEqual(b.hosts.hosts, profiles)
        XCTAssertEqual(HostStore(directory: b.directory).hosts, profiles)
        XCTAssertTrue(HostActivityStore(directory: b.directory).lastRexPane.isEmpty)
        let value = try XCTUnwrap(cloud.values[SyncKeys.host(project.id)])
        let record = try XCTUnwrap(SyncCoding.decode(HostRecord.self, from: value))
        XCTAssertEqual(record.host, project)
        let json = String(decoding: value, as: UTF8.self)
        for part in ["private", "Editor", "review", String(pane.id.dropFirst(6)), String(pane.sessionID.dropFirst(8))] {
            XCTAssertFalse(json.localizedCaseInsensitiveContains(part))
        }
        a.sync.onRemoteHostDelete = { activity.forget($0) }
        try b.hosts.delete(id: project.id)
        exchange()
        XCTAssertEqual(a.names, ["shell", "roaming"])
        XCTAssertTrue(HostActivityStore(directory: a.directory).lastRexPane.isEmpty)
    }

    func testEditAndDeleteReachTheOtherDevice() throws {
        let a = makeDevice(), b = makeDevice()
        var one = host("one")
        try a.hosts.save(one)
        try a.hosts.save(host("two"))
        exchange()
        one.port = 2200
        try b.hosts.save(one)
        exchange()
        XCTAssertEqual(a.hosts.host(id: one.id)?.port, 2200)
        try a.hosts.delete(id: one.id)
        exchange()
        XCTAssertNil(b.hosts.host(id: one.id))
        XCTAssertEqual(b.names, ["two"])
        XCTAssertEqual(b.remoteDeletes, [one.id], "the other device cleans up the deleted host's password")
        XCTAssertEqual(a.remoteDeletes, [])
    }

    func testAMoveOnOneDeviceAndAnEditOnTheOtherBothSurvive() throws {
        let a = makeDevice(), b = makeDevice()
        let hosts = ["one", "two", "three"].map { host($0) }
        for h in hosts { try a.hosts.save(h) }
        exchange()
        XCTAssertEqual(b.names, ["one", "two", "three"])
        try a.hosts.move(fromOffsets: [2], toOffset: 0)
        var two = hosts[1]
        two.username = "changed"
        try b.hosts.save(two)
        exchange()
        XCTAssertEqual(a.names, ["three", "one", "two"])
        XCTAssertEqual(b.names, ["three", "one", "two"])
        XCTAssertEqual(a.hosts.host(id: two.id)?.username, "changed")
    }

    func testFirstJoinMergesAndPutsTheNewDevicesHostsAfter() throws {
        let a = makeDevice()
        try a.hosts.save(host("a1"))
        try a.hosts.save(host("a2"))
        a.setSetting("b", AppSettings.paletteKey)
        exchange()
        // A device that has been used on its own (hosts, a theme) signs in.
        let b = makeDevice(start: false)
        try b.hosts.save(host("b1"))
        try b.hosts.save(host("b2"))
        b.defaults.set("a", forKey: AppSettings.paletteKey)
        b.defaults.set(16.0, forKey: TerminalFontSize.key)
        _ = cloud.exchange()   // b's cache fills with iCloud's contents, as the system does
        b.start()
        exchange()
        XCTAssertEqual(b.names, ["a1", "a2", "b1", "b2"])
        XCTAssertEqual(a.names, ["a1", "a2", "b1", "b2"])
        XCTAssertEqual(b.defaults.string(forKey: AppSettings.paletteKey), "b", "joining takes iCloud's theme")
        XCTAssertEqual(a.defaults.double(forKey: TerminalFontSize.key), 16, "and fills in what iCloud didn't have")
    }

    func testSettingsSyncPerKey() throws {
        let a = makeDevice(), b = makeDevice()
        a.setSetting(true, AppSettings.keySoundKey)
        b.setSetting(PredictionMode.always.rawValue, AppSettings.predictionModeKey)
        exchange()
        XCTAssertTrue(b.defaults.bool(forKey: AppSettings.keySoundKey))
        XCTAssertEqual(a.defaults.string(forKey: AppSettings.predictionModeKey), PredictionMode.always.rawValue)
        b.setSetting(false, AppSettings.keySoundKey)
        exchange()
        XCTAssertFalse(a.defaults.bool(forKey: AppSettings.keySoundKey))
        // Not synced: anything outside the list.
        a.setSetting(true, "someDeviceThing")
        exchange()
        XCTAssertNil(b.defaults.object(forKey: "someDeviceThing"))
        XCTAssertFalse(cloud.values.keys.contains { $0.contains(CloudSync.enabledKey) || $0.contains("syncKeychain") })
    }

    func testSwitchingOffStopsBothWaysAndOnAgainMerges() throws {
        let a = makeDevice(), b = makeDevice()
        try a.hosts.save(host("shared"))
        exchange()
        b.sync.setEnabled(false)
        XCTAssertEqual(b.sync.status, .off)
        try b.hosts.save(host("b-only"))
        try a.hosts.save(host("a-only"))
        exchange()
        XCTAssertEqual(b.names, ["shared", "b-only"], "nothing pulled while off")
        XCTAssertEqual(a.names, ["shared", "a-only"], "nothing pushed while off")
        b.sync.setEnabled(true)
        exchange()
        XCTAssertEqual(Set(a.names), ["shared", "a-only", "b-only"])
        XCTAssertEqual(a.names, b.names)
    }

    func testWithoutICloudNothingIsTouched() throws {
        let a = makeDevice(start: false)
        a.available = false
        a.start()
        XCTAssertEqual(a.sync.status, .unavailable)
        try a.hosts.save(host("local"))
        try a.knownHosts.trust(HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:x"), hostname: "h", port: 22)
        a.setSetting("b", AppSettings.paletteKey)
        XCTAssertTrue(a.store.allData().isEmpty)
        XCTAssertEqual((a.store as! FakeDeviceStore).synchronizeCount, 0)
        XCTAssertEqual(a.names, ["local"], "the app works as before")
        // Signing in later merges what was made meanwhile.
        a.available = true
        a.sync.accountChanged()
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(a.hosts.hosts[0].id)))
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testAccountChangeJoinsTheNewAccountsData() throws {
        let a = makeDevice()
        try a.hosts.save(host("mine"))
        exchange()
        // The device signs into another account whose store has its own host.
        let other = SyncClock()
        let theirs = HostRecord(host: host("theirs"), modified: other.tick(), rank: 0, rankModified: other.tick())
        let store = a.store as! FakeDeviceStore
        _ = store.replaceCache(with: [SyncKeys.host(theirs.host!.id): SyncCoding.encode(theirs)])
        a.sync.handle(CloudChange(reason: .accountChange, keys: []))
        XCTAssertEqual(a.names, ["theirs", "mine"], "this device's data stays, after the account's own")
        XCTAssertNotNil(store.data(forKey: SyncKeys.host(a.hosts.hosts[1].id)))
    }

    func testKnownHostsNeverSwapAPinnedKey() throws {
        let a = makeDevice(), b = makeDevice()
        let old = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:old")
        let new = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:new")
        try a.knownHosts.trust(old, hostname: "h.example.net", port: 22)
        exchange()
        XCTAssertEqual(b.knownHosts.key(hostname: "h.example.net", port: 22), old, "union: adopted")
        // The server was reinstalled; device A accepted the new key through the warning.
        try a.knownHosts.trust(new, hostname: "h.example.net", port: 22)
        exchange()
        XCTAssertEqual(b.knownHosts.key(hostname: "h.example.net", port: 22), old, "B keeps its pin")
        XCTAssertEqual(b.knownHosts.decision(presented: new, hostname: "h.example.net", port: 22),
                       .changed(previous: old), "so B's next connection shows the changed-key warning")
        XCTAssertEqual(a.knownHosts.key(hostname: "h.example.net", port: 22), new)
        // A third device with no pin takes the newest.
        let c = makeDevice()
        exchange()
        XCTAssertEqual(c.knownHosts.key(hostname: "h.example.net", port: 22), new)
    }

    func testAForgetElsewhereIsHonoured() throws {
        let a = makeDevice(), b = makeDevice()
        let key = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:k")
        try a.knownHosts.trust(key, hostname: "fd00::1", port: 2200)
        exchange()
        XCTAssertEqual(b.knownHosts.key(hostname: "fd00::1", port: 2200), key)
        try b.knownHosts.forget(hostname: "fd00::1", port: 2200)
        exchange()
        XCTAssertNil(a.knownHosts.key(hostname: "fd00::1", port: 2200))
        XCTAssertEqual(a.knownHosts.decision(presented: key, hostname: "fd00::1", port: 2200), .unknown)
    }

    func testTombstonesExpire() throws {
        let time = TestTime()
        let a = makeDevice(time: time)
        let gone = host("gone")
        try a.hosts.save(gone)
        try a.hosts.delete(id: gone.id)
        exchange()
        XCTAssertNotNil(cloud.values[SyncKeys.host(gone.id)])
        time.advance(SyncRules.tombstoneLifetime + 60)
        a.sync.mergeAll()
        exchange()
        XCTAssertNil(cloud.values[SyncKeys.host(gone.id)], "removed from iCloud")
        XCTAssertNil(a.hosts.record(for: gone.id), "and from the device")
    }

    func testANewerFormatRecordIsNotOverwritten() throws {
        let a = makeDevice()
        var h = host("future")
        var record = HostRecord(host: h, modified: Date(), rank: 0, rankModified: Date())
        record.v = SyncRules.recordVersion + 1
        let data = SyncCoding.encode(record)
        (a.store as! FakeDeviceStore).set(data, forKey: SyncKeys.host(h.id))
        a.sync.mergeAll()
        XCTAssertNil(a.hosts.host(id: h.id), "not understood, not taken")
        h.name = "edited here"
        try a.hosts.save(h)
        XCTAssertEqual(a.store.data(forKey: SyncKeys.host(h.id)), data, "and not overwritten")
    }

    // MARK: Quota

    private func fill(_ store: CloudKeyValueStore, leaving room: Int) {
        let used = store.allData().reduce(0) { $0 + CloudLimits.cost(key: $1.key, value: $1.value) }
        var remaining = CloudLimits.byteBudget - used - room
        var index = 0
        while remaining > 0 {
            let size = min(8000, remaining - 8)
            guard size > 0 else { break }
            store.set(Data(repeating: 0x20, count: size), forKey: "pad.\(index)")
            remaining -= size + "pad.\(index)".utf8.count
            index += 1
        }
    }

    func testAtTheLimitNewRecordsStayLocalAndTheStatusSaysSo() throws {
        let a = makeDevice()
        fill(a.store, leaving: 100)
        try a.hosts.save(host("fits-nowhere"))
        XCTAssertEqual(a.sync.status, .full(count: 1))
        XCTAssertEqual(a.names, ["fits-nowhere"], "kept on the device")
        XCTAssertNil(a.store.data(forKey: SyncKeys.host(a.hosts.hosts[0].id)))
    }

    func testRoomIsMadeByDroppingOldDeletesFirst() throws {
        let a = makeDevice()
        for index in 0..<3 {
            let h = host("old\(index)")
            try a.hosts.save(h)
            try a.hosts.delete(id: h.id)
        }
        fill(a.store, leaving: 150)
        let keep = host("keep")
        try a.hosts.save(keep)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(keep.id)), "written, in place of a tombstone")
        XCTAssertLessThan(a.store.allData().keys.filter { $0.hasPrefix(SyncKeys.hostPrefix) }.count, 4)
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testTheKeyCountLimitIsKept() throws {
        let a = makeDevice()
        for index in 0..<(CloudLimits.keyBudget - 1) {
            a.store.set(Data([1]), forKey: "pad.\(index)")
        }
        try a.hosts.save(host("last-one-in"))
        try a.hosts.save(host("one-too-many"))
        XCTAssertEqual(a.store.allData().count, CloudLimits.keyBudget)
        XCTAssertEqual(a.sync.status, .full(count: 1))
    }

    func testAnOversizedHostStaysLocal() throws {
        let a = makeDevice()
        var big = host("big")
        big.startupCommand = String(repeating: "x", count: CloudLimits.maxRecordBytes)
        try a.hosts.save(big)
        XCTAssertNil(a.store.data(forKey: SyncKeys.host(big.id)))
        XCTAssertEqual(a.sync.status, .full(count: 1))
        big.startupCommand = "tmux"
        try a.hosts.save(big)
        XCTAssertNotNil(a.store.data(forKey: SyncKeys.host(big.id)))
        if case .synced = a.sync.status {} else { XCTFail("\(a.sync.status)") }
    }

    func testAQuotaReportFromTheSystemDropsDeletesAndShows() throws {
        let a = makeDevice()
        let h = host("x")
        try a.hosts.save(h)
        try a.hosts.delete(id: h.id)
        exchange()
        a.sync.handle(CloudChange(reason: .quotaViolation, keys: []))
        XCTAssertNil(a.store.data(forKey: SyncKeys.host(h.id)), "tombstones go first")
        XCTAssertEqual(a.sync.status, .full(count: 1))
        a.sync.handle(CloudChange(reason: .serverChange, keys: []))
        if case .synced = a.sync.status {} else { XCTFail("clears once within budget: \(a.sync.status)") }
    }

    func testInitialSyncAndForegroundMerge() throws {
        let a = makeDevice()
        try a.hosts.save(host("one"))
        exchange()
        let b = makeDevice()   // empty until iCloud's first download arrives
        XCTAssertEqual(b.names, [])
        _ = cloud.exchange()
        b.sync.handle(CloudChange(reason: .initialSync, keys: []))
        XCTAssertEqual(b.names, ["one"])
        let before = (b.store as! FakeDeviceStore).synchronizeCount
        b.sync.connect()
        XCTAssertEqual((b.store as! FakeDeviceStore).synchronizeCount, before + 1, "foreground asks iCloud for news")
    }
}

// MARK: - Keychain

final class KeychainSyncTests: XCTestCase {
    private var store: CredentialStore!
    private var prefix: String!

    override func setUp() {
        prefix = "dev.ducktyping.clack.synctest." + UUID().uuidString.prefix(8)
        store = CredentialStore(servicePrefix: prefix, preferences: nil)
    }

    override func tearDown() {
        for service in [store.passwordService, store.keyService, prefix + ".moshresume"] {
            for synchronizable in [true, false] {
                for item in (try? CredentialStore.items(service: service, synchronizable: synchronizable)) ?? [] {
                    try? CredentialStore.delete(service: service, account: item.account,
                                                synchronizable: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any)
                }
            }
        }
    }

    private static let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nbm90IGEga2V5\n-----END OPENSSH PRIVATE KEY-----"

    func testSwitchingOnMovesItemsAndOffKeepsTheSyncedCopies() async throws {
        let hostID = UUID()
        try await store.setPassword("secret", hostID: hostID)
        let key = try await store.importKey(name: "laptop", openSSH: Self.keyText, passphrase: "pp")
        // Another Keychain item of the app (the mosh resume lane's, say): must never move.
        try CredentialStore.upsert(service: prefix + ".moshresume", account: "session", label: nil,
                                   data: Data("s".utf8), scope: .local)
        var counts = try await store.counts()
        XCTAssertEqual(counts.local, 2)
        XCTAssertEqual(counts.synchronizable, 0)

        let on = try await store.setSynchronizes(true)
        XCTAssertEqual(on.copied, 2)
        XCTAssertTrue(store.synchronizes)
        counts = try await store.counts()
        XCTAssertEqual(counts.local, 0, "no this-device copies left")
        XCTAssertEqual(counts.synchronizable, 2)
        let password = try await store.password(hostID: hostID)
        XCTAssertEqual(password, "secret")
        let material = try await store.keyMaterial(id: key.id)
        XCTAssertEqual(material?.passphrase, "pp")
        let keys = try await store.listKeys()
        XCTAssertEqual(keys, [key])
        XCTAssertEqual(try CredentialStore.items(service: prefix + ".moshresume", synchronizable: true).count, 0)
        XCTAssertEqual(try CredentialStore.items(service: prefix + ".moshresume", synchronizable: false).count, 1)

        let off = try await store.setSynchronizes(false)
        XCTAssertEqual(off.copied, 2)
        XCTAssertFalse(store.synchronizes)
        counts = try await store.counts()
        XCTAssertEqual(counts.local, 2, "this device has its own copies again")
        XCTAssertEqual(counts.synchronizable, 2, "iCloud's copies are left for the other devices")
        let localPassword = try await store.password(hostID: hostID)
        XCTAssertEqual(localPassword, "secret")
        // Off: deleting here deletes this device's copy only.
        try await store.deletePassword(hostID: hostID)
        counts = try await store.counts()
        XCTAssertEqual(counts.local, 1)
        XCTAssertEqual(counts.synchronizable, 2)
    }

    func testWritesWhileOnAreSynchronizableAndFoundInBothForms() async throws {
        store.synchronizes = true
        let hostID = UUID()
        try await store.setPassword("one", hostID: hostID)
        var counts = try await store.counts()
        XCTAssertEqual(counts.synchronizable, 1)
        XCTAssertEqual(counts.local, 0)
        // A this-device copy left over from an interrupted switch is still found…
        let other = UUID()
        try CredentialStore.upsert(service: store.passwordService, account: other.uuidString, label: nil,
                                   data: Data("left".utf8), scope: .local)
        let leftover = try await store.password(hostID: other)
        XCTAssertEqual(leftover, "left")
        // …and moved by finishing the switch.
        await store.finishSwitchingOn()
        counts = try await store.counts()
        XCTAssertEqual(counts.local, 0)
        XCTAssertEqual(counts.synchronizable, 2)
        // On: a delete removes every copy.
        try await store.deletePassword(hostID: hostID)
        let gone = try await store.password(hostID: hostID)
        XCTAssertNil(gone)
    }
}
