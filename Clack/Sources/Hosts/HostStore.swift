import Foundation
import ClackTransport

/// Saved hosts, persisted as JSON in Application Support. Holds no secrets:
/// passwords and private keys are in the Keychain (see `CredentialStore`).
///
/// Alongside the list it keeps what iCloud sync needs (see `HostRecord`): when each
/// host was last edited, its rank in the list, and tombstones for deleted hosts.
/// These are kept whether or not sync is on, so turning it on later merges correctly.
@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [HostProfile] = []

    /// Called after every change made on this device (not after `apply`), with the
    /// ids that changed. CloudSync pushes them.
    var onLocalChange: ((Set<UUID>) -> Void)?

    let clock: SyncClock
    private let fileURL: URL
    private var meta: [UUID: Meta] = [:]
    private var tombstones: [UUID: Date] = [:]

    struct Meta: Codable, Equatable {
        var modified: Date
        var rank: Double
        var rankModified: Date
    }

    init(directory: URL = HostStore.defaultDirectory, clock: SyncClock = SyncClock()) {
        self.fileURL = directory.appendingPathComponent("hosts.json")
        self.clock = clock
        if let stored = try? Self.load(from: fileURL) {
            hosts = stored.hosts
            for entry in stored.rexHosts ?? [] {
                hosts.insert(entry.host, at: min(max(0, entry.index), hosts.count))
            }
            meta = Self.byUUID(stored.meta ?? [:])
            tombstones = Self.byUUID(stored.tombstones ?? [:])
        }
        // Hosts saved before sync existed: never edited as far as sync knows, ranked in list order.
        var ranks = meta.mapValues(\.rank)
        _ = HostRanks.repair(order: hosts.map(\.id), ranks: &ranks)
        for host in hosts where meta[host.id] == nil {
            meta[host.id] = Meta(modified: .distantPast, rank: ranks[host.id]!, rankModified: .distantPast)
        }
        for stamp in meta.values { clock.observe(max(stamp.modified, stamp.rankModified)) }
        for date in tombstones.values { clock.observe(date) }
    }

    nonisolated static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Clack", isDirectory: true)
    }

    func host(id: UUID) -> HostProfile? {
        hosts.first { $0.id == id }
    }

    /// Finds a host by its display name or its hostname (for `-open`).
    func host(matching nameOrHostname: String) -> HostProfile? {
        let needle = nameOrHostname.lowercased()
        return hosts.first { $0.name.lowercased() == needle }
            ?? hosts.first { $0.hostname.lowercased() == needle }
    }

    /// A failed write must not leave an unsaved edit or deletion in the list.
    private func transaction(_ change: () throws -> Void) throws {
        let before = (hosts, meta, tombstones)
        do {
            try change()
        } catch {
            (hosts, meta, tombstones) = before
            throw error
        }
    }

    /// Inserts or replaces (by id), then saves.
    func save(_ host: HostProfile) throws {
        try transaction {
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                hosts[index] = host
            } else {
                hosts.append(host)
            }
            try commit(edited: [host.id])
        }
    }

    /// Adds a new host right after `id` (at the end if there is no such host), then saves.
    func insert(_ host: HostProfile, after id: UUID) throws {
        try transaction {
            if let index = hosts.firstIndex(where: { $0.id == id }) {
                hosts.insert(host, at: index + 1)
            } else {
                hosts.append(host)
            }
            try commit(edited: [host.id])
        }
    }

    /// Deletes a host. Hosts that connected through it as their jump host connect
    /// directly from now on (their reference is cleared, an edit that syncs).
    func delete(id: UUID) throws {
        try transaction {
            guard hosts.contains(where: { $0.id == id }) else { return }
            hosts.removeAll { $0.id == id }
            var cleared: Set<UUID> = []
            for index in hosts.indices where hosts[index].jumpHostID == id {
                hosts[index].jumpHostID = nil
                cleared.insert(hosts[index].id)
            }
            meta[id] = nil
            tombstones[id] = clock.tick()
            try commit(edited: cleared, also: [id])
        }
    }

    /// The hosts that connect through `id` as their jump host.
    func hostsJumping(through id: UUID) -> [HostProfile] {
        hosts.filter { $0.jumpHostID == id }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        try transaction {
            // The moved hosts are re-placed between their new neighbours; the rest keep their ranks.
            for index in source where hosts.indices.contains(index) { meta[hosts[index].id]?.rank = .nan }
            hosts.move(fromOffsets: source, toOffset: destination)
            try commit(edited: [])
        }
    }

    // MARK: Groups

    /// The groups in use, in the order the hosts screen lists them.
    var groupNames: [String] { HostSections.groupNames(hosts) }

    /// A move inside one group's section (offsets are within that section). The other
    /// hosts keep their places in the whole list.
    func move(inGroup group: String?, fromOffsets source: IndexSet, toOffset destination: Int) throws {
        try transaction {
            let section = hosts.filter { $0.group == group }.map(\.id)
            var reordered = section
            reordered.move(fromOffsets: source, toOffset: destination)
            guard reordered != section else { return }
            for index in source where section.indices.contains(index) { meta[section[index]]?.rank = .nan }
            var slots = reordered.makeIterator()
            let byID = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            hosts = hosts.map { $0.group == group ? byID[slots.next()!]! : $0 }
            try commit(edited: [])
        }
    }

    /// Puts a host in a group (nil: ungrouped).
    func setGroup(_ group: String?, for id: UUID) throws {
        try transaction {
            guard let index = hosts.firstIndex(where: { $0.id == id }), hosts[index].group != group else { return }
            hosts[index].group = group
            try commit(edited: [id])
        }
    }

    /// Renames a group on every host in it (into another group's name: they join it).
    func renameGroup(_ old: String, to new: String) throws {
        try transaction {
            guard old != new else { return }
            var edited: Set<UUID> = []
            for index in hosts.indices where hosts[index].group == old {
                hosts[index].group = new
                edited.insert(hosts[index].id)
            }
            guard !edited.isEmpty else { return }
            try commit(edited: edited)
        }
    }

    /// Ends a group: its hosts stay, ungrouped.
    func deleteGroup(_ name: String) throws {
        try transaction {
            var edited: Set<UUID> = []
            for index in hosts.indices where hosts[index].group == name {
                hosts[index].group = nil
                edited.insert(hosts[index].id)
            }
            guard !edited.isEmpty else { return }
            try commit(edited: edited)
        }
    }

    // MARK: Import

    /// Adds `created` (at the end, in order) and replaces `updated` (by id) in one save:
    /// all of it or, if saving fails, none. The receipt undoes exactly this.
    @discardableResult
    func importHosts(created: [HostProfile], updated: [HostProfile]) throws -> HostImportReceipt {
        let saved = (hosts, meta, tombstones)
        var receipt = HostImportReceipt()
        for host in updated {
            guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { continue }
            receipt.replaced.append(hosts[index])
            receipt.written.append(host)
            hosts[index] = host
        }
        let existing = Set(hosts.map(\.id))
        for host in created where !existing.contains(host.id) && !receipt.created.contains(host.id) {
            hosts.append(host)
            receipt.created.append(host.id)
        }
        do {
            try commit(edited: Set(receipt.created).union(receipt.written.map(\.id)))
        } catch {
            (hosts, meta, tombstones) = saved
            throw error
        }
        return receipt
    }

    /// Takes an import back in one save: its new hosts are deleted (hosts that went
    /// through them connect directly) and the hosts it updated get their old values
    /// back, unless they have been edited since (that edit is kept).
    func undoImport(_ receipt: HostImportReceipt) throws {
        let saved = (hosts, meta, tombstones)
        let removed = Set(receipt.created)
        let present = removed.filter { id in hosts.contains { $0.id == id } }
        hosts.removeAll { removed.contains($0.id) }
        var edited: Set<UUID> = []
        for (before, after) in zip(receipt.replaced, receipt.written) {
            guard let index = hosts.firstIndex(where: { $0.id == before.id }), hosts[index] == after else { continue }
            hosts[index] = before
            if let jump = before.jumpHostID, removed.contains(jump) { hosts[index].jumpHostID = nil }
            edited.insert(before.id)
        }
        for index in hosts.indices where hosts[index].jumpHostID.map(removed.contains) == true {
            hosts[index].jumpHostID = nil
            edited.insert(hosts[index].id)
        }
        let stamp = clock.tick()
        for id in present {
            meta[id] = nil
            tombstones[id] = stamp
        }
        do {
            try commit(edited: edited, also: Set(present))
        } catch {
            (hosts, meta, tombstones) = saved
            throw error
        }
    }

    /// Stamps edited hosts, re-ranks whatever the change put out of order, saves, and
    /// reports every id whose record changed.
    private func commit(edited: Set<UUID>, also: Set<UUID> = []) throws {
        let now = clock.tick()
        var changed = also.union(edited)
        for id in edited {
            meta[id, default: Meta(modified: now, rank: .nan, rankModified: now)].modified = now
            tombstones[id] = nil
        }
        changed.formUnion(rerank(at: now))
        try persist()
        onLocalChange?(changed)
    }

    private func rerank(at now: Date) -> Set<UUID> {
        var ranks = meta.compactMapValues { $0.rank.isNaN ? nil : $0.rank }
        let changed = HostRanks.repair(order: hosts.map(\.id), ranks: &ranks)
        for id in changed {
            meta[id]?.rank = ranks[id]!
            meta[id]?.rankModified = now
        }
        return changed
    }

    // MARK: Sync

    /// This device's record for a host: the host, its tombstone, or nil if unknown.
    func record(for id: UUID) -> HostRecord? {
        if let host = host(id: id), let meta = meta[id] {
            return HostRecord(host: host, modified: meta.modified, rank: meta.rank, rankModified: meta.rankModified)
        }
        return tombstones[id].map(HostRecord.tombstone(at:))
    }

    /// Every id this device has a record for (hosts and tombstones).
    var recordIDs: Set<UUID> { Set(hosts.map(\.id)).union(tombstones.keys) }

    /// The highest rank in the list (nil when it is empty).
    var maxRank: Double? { hosts.compactMap { meta[$0.id]?.rank }.max() }

    /// Takes merged records (from iCloud) as this device's own: adds, replaces and
    /// removes hosts, re-sorts by rank, saves. Doesn't call `onLocalChange`.
    /// Returns the ids of hosts that were removed.
    @discardableResult
    func apply(_ records: [UUID: HostRecord]) -> Set<UUID> {
        var removed = Set<UUID>()
        for (id, record) in records {
            clock.observe(max(record.modified, record.rankModified))
            if let host = record.host {
                var host = host
                host.id = id
                if let index = hosts.firstIndex(where: { $0.id == id }) {
                    hosts[index] = host
                } else {
                    hosts.append(host)
                }
                meta[id] = Meta(modified: record.modified, rank: record.rank, rankModified: record.rankModified)
                tombstones[id] = nil
            } else {
                if hosts.contains(where: { $0.id == id }) { removed.insert(id) }
                hosts.removeAll { $0.id == id }
                meta[id] = nil
                tombstones[id] = record.modified
            }
        }
        guard !records.isEmpty else { return removed }
        let rankOf = meta.mapValues(\.rank)
        hosts.sort { a, b in
            let (ra, rb) = (rankOf[a.id] ?? 0, rankOf[b.id] ?? 0)
            return ra != rb ? ra < rb : a.id.uuidString < b.id.uuidString
        }
        do { try persist() } catch { NSLog("Clack: could not save synced hosts: %@", "\(error)") }
        return removed
    }

    /// Forgets tombstones older than the sync lifetime. Returns their ids.
    @discardableResult
    func purgeTombstones(now: Date) -> Set<UUID> {
        let expired = Set(tombstones.filter { SyncRules.isExpired(deletedAt: $0.value, now: now) }.keys)
        guard !expired.isEmpty else { return [] }
        for id in expired { tombstones[id] = nil }
        try? persist()
        return expired
    }

    private func persist() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Clack 1.1 rejects the entire hosts array on an unknown carrier.
        // Keep it readable if a tester reinstalls the App Store version.
        let rex = hosts.enumerated().compactMap { index, host in
            host.carrier == .rex ? RexEntry(index: index, host: host) : nil
        }
        let stored = StoredHosts(version: 2, hosts: hosts.filter { $0.carrier != .rex },
                                 rexHosts: rex.isEmpty ? nil : rex,
                                 meta: Dictionary(uniqueKeysWithValues: meta.map { ($0.key.uuidString, $0.value) }),
                                 tombstones: Dictionary(uniqueKeysWithValues: tombstones.map { ($0.key.uuidString, $0.value) }))
        let data = try encoder.encode(stored)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
    }

    private static func load(from url: URL) throws -> StoredHosts? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(StoredHosts.self, from: data)
    }

    private static func byUUID<V>(_ values: [String: V]) -> [UUID: V] {
        Dictionary(uniqueKeysWithValues: values.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }

    private struct RexEntry: Codable {
        let index: Int
        let host: HostProfile
    }

    /// Version 1 had only `hosts`; version 2 adds the sync bookkeeping, keyed by host id.
    /// (Jump hosts and forwards live in the host records themselves; old files decode
    /// without them.)
    private struct StoredHosts: Codable {
        var version: Int
        var hosts: [HostProfile]
        var rexHosts: [RexEntry]?
        var meta: [String: Meta]?
        var tombstones: [String: Date]?
    }
}

/// What one import did, so it can be taken back in one step (`HostStore.undoImport`).
struct HostImportReceipt: Equatable {
    /// Hosts it added.
    var created: [UUID] = []
    /// Hosts it changed, as they were before, and as it left them.
    var replaced: [HostProfile] = []
    var written: [HostProfile] = []

    var isEmpty: Bool { created.isEmpty && replaced.isEmpty }
}

extension HostProfile {
    /// This host with other forwards (the editor's unsaved ones, for the live panel).
    func with(forwards: [PortForward]) -> HostProfile {
        var copy = self
        copy.forwards = forwards
        return copy
    }
}
