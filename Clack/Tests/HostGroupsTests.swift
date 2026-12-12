import ClackTransport
import XCTest
@testable import Clack

// Groups (sections, the store, collapse state, sync) and the hosts screen's search.

private func host(_ name: String, group: String? = nil, user: String = "user", hostname: String? = nil,
                  via: HostProfile? = nil) -> HostProfile {
    HostProfile(name: name, hostname: hostname ?? name + ".example.net", username: user, auth: .password,
                jumpHostID: via?.id, group: group)
}

// MARK: - Sections and names

final class HostSectionsTests: XCTestCase {
    func testWithoutGroupsThereIsOneHeaderlessSection() {
        let hosts = [host("a"), host("b")]
        XCTAssertEqual(HostSections.sections(hosts), [HostSections.Section(group: nil, hosts: hosts)])
        XCTAssertTrue(HostSections.sections([]).isEmpty)
    }

    func testUngroupedFirstThenGroupsByNameKeepingListOrder() {
        let hosts = [host("w2", group: "work"), host("loose"), host("h1", group: "homelab"),
                     host("w1", group: "work"), host("z", group: "Zeta"), host("x10", group: "lab 10"), host("x9", group: "lab 9")]
        let sections = HostSections.sections(hosts)
        XCTAssertEqual(sections.map(\.group), [nil, "homelab", "lab 9", "lab 10", "work", "Zeta"], "natural, case-blind order")
        XCTAssertEqual(sections.last { $0.group == "work" }?.hosts.map(\.name), ["w2", "w1"], "the manual order within a group")
        XCTAssertEqual(HostSections.groupNames(hosts), ["homelab", "lab 9", "lab 10", "work", "Zeta"])
    }

    func testGroupNamesAreTidiedAndMatchExistingOnesWithoutCase() {
        XCTAssertEqual(HostSections.normalized("  home \n lab  "), "home lab")
        XCTAssertNil(HostSections.normalized("   \n "))
        XCTAssertEqual(HostSections.normalized("WORK", existing: ["work"]), "work")
        XCTAssertEqual(HostSections.normalized(String(repeating: "x", count: 60))?.count, HostSections.maxNameLength)
    }

    func testCollapseStateRoundTripsAsLines() {
        let names: Set<String> = ["work", "home lab"]
        XCTAssertEqual(HostGroupCollapse.decode(HostGroupCollapse.encode(names)), names)
        XCTAssertEqual(HostGroupCollapse.decode(""), [])
    }

    func testCollapseStateIsNotASyncedSetting() {
        XCTAssertNil(SyncedSettings.setting(HostGroupCollapse.key))
    }
}

// MARK: - Search

final class HostFilterTests: XCTestCase {
    private let bastion = host("bastion", group: "work", user: "ops")
    private lazy var hosts = [
        host("Café server", hostname: "cafe.example.net"),
        host("db", group: "work", user: "postgres", hostname: "192.0.2.40", via: bastion),
        bastion,
        host("nas", group: "homelab", user: "admin"),
        host("web", user: "deploy", hostname: "db-proxy.example.net"),
    ]

    private func names(_ query: String) -> [String] {
        let all = hosts
        return HostFilter.filter(all, query: query, jumpName: { h in h.jumpHostID.flatMap { id in all.first { $0.id == id }?.name } })
            .map(\.name)
    }

    func testAnEmptyQueryIsTheWholeList() {
        XCTAssertEqual(names(""), hosts.map(\.name))
        XCTAssertEqual(names("   "), hosts.map(\.name))
    }

    func testMatchesEveryField() {
        XCTAssertEqual(names("nas"), ["nas"])
        XCTAssertEqual(names("192.0.2"), ["db"], "hostname")
        XCTAssertEqual(names("postgres"), ["db"], "user")
        XCTAssertEqual(names("homelab"), ["nas"], "group")
        XCTAssertEqual(names("bastion"), ["bastion", "db"], "jump host's name (and the name match first)")
    }

    func testCaseAndAccentsDontMatter() {
        XCTAssertEqual(names("CAFE"), ["Café server"])
        XCTAssertEqual(names("café"), ["Café server"])
        XCTAssertEqual(names("SÉRVER"), ["Café server"])
    }

    func testEveryWordMustMatchSomewhere() {
        XCTAssertEqual(names("work ops"), ["bastion"])
        XCTAssertEqual(names("work nas"), [])
    }

    func testNameMatchesComeFirst() {
        XCTAssertEqual(names("db"), ["db", "web"], "db by name, web by its hostname")
    }

    func testSearchStartsWithTwoHosts() {
        XCTAssertEqual(HostFilter.searchThreshold, 1)
    }
}

// MARK: - Store

@MainActor
final class HostGroupStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testPasswordKeepForgetAndRollbackOnDiskFailure() async throws {
        let credentials = CredentialStore(servicePrefix: "dev.ducktyping.clack.tests." + UUID().uuidString, preferences: nil)
        let store = HostStore(directory: directory)
        let server = host("test")
        try await store.save(server, password: "example", forget: false, credentials: credentials)
        try await store.save(server, password: "", forget: false, credentials: credentials)
        let kept = try await credentials.password(hostID: server.id)
        XCTAssertEqual(kept, "example")
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        var changed = server
        changed.name = "updated"
        do {
            try await store.save(changed, password: "new", forget: false, credentials: credentials)
            XCTFail("A file in place of the directory must prevent saving")
        } catch {}
        let restored = try await credentials.password(hostID: server.id)
        XCTAssertEqual(restored, "example")
        XCTAssertThrowsError(try store.delete(id: server.id))
        XCTAssertEqual(store.hosts, [server])
        try FileManager.default.removeItem(at: directory)
        try await store.save(server, password: "", forget: true, credentials: credentials)
        let forgotten = try await credentials.password(hostID: server.id)
        XCTAssertNil(forgotten)
    }

    func testGroupsSurviveARelaunch() throws {
        let store = HostStore(directory: directory)
        try store.save(host("a", group: "work"))
        try store.save(host("b"))
        let reloaded = HostStore(directory: directory)
        XCTAssertEqual(reloaded.hosts.map(\.group), ["work", nil])
        XCTAssertEqual(reloaded.groupNames, ["work"])
    }

    func testSettingAGroupIsAnEditThatSyncs() throws {
        let store = HostStore(directory: directory)
        let a = host("a")
        try store.save(a)
        var changed: Set<UUID> = []
        store.onLocalChange = { changed.formUnion($0) }
        try store.setGroup("homelab", for: a.id)
        XCTAssertEqual(store.host(id: a.id)?.group, "homelab")
        XCTAssertEqual(changed, [a.id])
        changed = []
        try store.setGroup("homelab", for: a.id)
        XCTAssertTrue(changed.isEmpty, "no change, nothing to push")
    }

    func testRenameMovesEveryHostAndCanJoinAnotherGroup() throws {
        let store = HostStore(directory: directory)
        for h in [host("a", group: "wrk"), host("b", group: "wrk"), host("c", group: "work"), host("d")] { try store.save(h) }
        try store.renameGroup("wrk", to: "work")
        XCTAssertEqual(store.hosts.map(\.group), ["work", "work", "work", nil])
        XCTAssertEqual(store.groupNames, ["work"])
    }

    func testDeletingAGroupKeepsItsHosts() throws {
        let store = HostStore(directory: directory)
        for h in [host("a", group: "work"), host("b", group: "work"), host("c")] { try store.save(h) }
        try store.deleteGroup("work")
        XCTAssertEqual(store.hosts.map(\.name), ["a", "b", "c"])
        XCTAssertTrue(store.hosts.allSatisfy { $0.group == nil })
        XCTAssertEqual(store.groupNames, [])
    }

    func testAMoveInsideAGroupLeavesTheOthersWhereTheyAre() throws {
        let store = HostStore(directory: directory)
        // Whole list: w1 x w2 y w3 (w = work, x/y ungrouped).
        for h in [host("w1", group: "work"), host("x"), host("w2", group: "work"), host("y"), host("w3", group: "work")] {
            try store.save(h)
        }
        try store.move(inGroup: "work", fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(store.hosts.map(\.name), ["w3", "x", "w1", "y", "w2"])
        XCTAssertEqual(HostSections.sections(store.hosts).first { $0.group == "work" }?.hosts.map(\.name), ["w3", "w1", "w2"])
        try store.move(inGroup: nil, fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(store.hosts.map(\.name), ["w3", "y", "w1", "x", "w2"])
        // Ranks follow the list, so a relaunch (and sync) keeps the order.
        XCTAssertEqual(HostStore(directory: directory).hosts.map(\.name), ["w3", "y", "w1", "x", "w2"])
        let ranks = store.hosts.compactMap { store.record(for: $0.id)?.rank }
        XCTAssertEqual(ranks, ranks.sorted())
    }
}

// MARK: - Sync

final class HostGroupSyncMergeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testAnUngroupedHostEncodesTheSameBytesAsBefore() throws {
        let plain = HostProfile(id: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!, name: "old",
                                hostname: "old.example.net", username: "u", auth: .password)
        let before = #"{"auth":{"password":{}},"carrier":"ssh","hostname":"old.example.net","id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","port":22,"username":"u"}"#
        XCTAssertEqual(String(decoding: SyncCoding.encode(plain), as: UTF8.self), before)
    }

    func testARecordFromBeforeGroupsDecodesUngrouped() throws {
        let json = #"{"v":1,"host":{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","hostname":"old.example.net","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"},"modified":800000000,"rank":2,"rankModified":800000000}"#
        let old = try XCTUnwrap(SyncCoding.decode(HostRecord.self, from: Data(json.utf8)))
        XCTAssertNil(old.host?.group)
        XCTAssertEqual(old.v, 1, "groups ride in the same record version")
    }

    func testTheGroupRidesInTheRecordAndTheLaterEditWins() {
        var a = host("db")
        let before = HostRecord(host: a, modified: t0, rank: 1, rankModified: t0)
        a.group = "work"
        let after = HostRecord(host: a, modified: t0.addingTimeInterval(5), rank: 1, rankModified: t0)
        XCTAssertEqual(HostMerge.merge(before, after)?.host?.group, "work")
        XCTAssertEqual(HostMerge.merge(after, before)?.host?.group, "work", "both directions agree")
        XCTAssertEqual(SyncCoding.decode(HostRecord.self, from: SyncCoding.encode(after)), after)
    }

    func testAnOlderBuildsLaterEditDropsTheGroup() throws {
        // The rule for fields added to a host (as with jump hosts and forwards): the
        // record version stays 1, so an older build still reads the host (without the
        // group); if it edits the host later, its record has no group and wins.
        var db = host("db", group: "work")
        let grouped = HostRecord(host: db, modified: t0, rank: 1, rankModified: t0)
        db.group = nil
        let olderEdit = SyncCoding.encode(HostRecord(host: db, modified: t0.addingTimeInterval(10), rank: 1, rankModified: t0))
        XCTAssertFalse(String(decoding: olderEdit, as: UTF8.self).contains("group"), "what an older build writes")
        let older = try XCTUnwrap(SyncCoding.decode(HostRecord.self, from: olderEdit))
        XCTAssertNil(HostMerge.merge(grouped, older)?.host?.group)
    }
}

@MainActor
final class HostGroupTwoDeviceSyncTests: XCTestCase {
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

    func testGroupsReachTheOtherDeviceAndRenamesFollow() throws {
        let a = makeDevice(), b = makeDevice()
        let one = host("one", group: "work"), two = host("two", group: "work"), three = host("three")
        for h in [one, two, three] { try a.hosts.save(h) }
        exchange()
        XCTAssertEqual(b.hosts.groupNames, ["work"])
        XCTAssertEqual(b.hosts.host(id: one.id)?.group, "work")
        try b.hosts.renameGroup("work", to: "office")
        exchange()
        XCTAssertEqual(a.hosts.hosts.map(\.group), ["office", "office", nil])
        try a.hosts.deleteGroup("office")
        exchange()
        XCTAssertEqual(b.hosts.hosts.map(\.name), ["one", "two", "three"])
        XCTAssertEqual(b.hosts.groupNames, [])
    }

    func testAGroupChangeOnOneDeviceAndAMoveOnTheOtherBothSurvive() throws {
        let a = makeDevice(), b = makeDevice()
        for h in [host("one"), host("two"), host("three")] { try a.hosts.save(h) }
        exchange()
        let three = try XCTUnwrap(b.hosts.host(matching: "three"))
        try a.hosts.setGroup("lab", for: three.id)
        try b.hosts.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        exchange()
        for device in [a, b] {
            XCTAssertEqual(device.hosts.hosts.map(\.name), ["three", "one", "two"])
            XCTAssertEqual(device.hosts.host(id: three.id)?.group, "lab")
        }
    }

    func testAnImportAndItsUndoSync() throws {
        let a = makeDevice(), b = makeDevice()
        let bastion = host("bastion", group: "Imported")
        let db = host("db", group: "Imported", via: bastion)
        let receipt = try a.hosts.importHosts(created: [bastion, db], updated: [])
        exchange()
        XCTAssertEqual(b.hosts.hosts.map(\.name), ["bastion", "db"])
        XCTAssertEqual(try JumpRoute.resolve(db, lookup: { b.hosts.host(id: $0) }).map(\.name), ["bastion"])
        try a.hosts.undoImport(receipt)
        exchange()
        XCTAssertTrue(b.hosts.hosts.isEmpty)
    }
}
