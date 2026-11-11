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

    /// Inserts or replaces (by id), then saves.
    func save(_ host: HostProfile) throws {
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        try commit(edited: [host.id])
    }

    /// Adds a new host right after `id` (at the end if there is no such host), then saves.
    func insert(_ host: HostProfile, after id: UUID) throws {
        if let index = hosts.firstIndex(where: { $0.id == id }) {
            hosts.insert(host, at: index + 1)
        } else {
            hosts.append(host)
        }
        try commit(edited: [host.id])
    }

    /// Deletes a host. Hosts that connected through it as their jump host connect
    /// directly from now on (their reference is cleared, an edit that syncs).
    func delete(id: UUID) throws {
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

    /// The hosts that connect through `id` as their jump host.
    func hostsJumping(through id: UUID) -> [HostProfile] {
        hosts.filter { $0.jumpHostID == id }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        // The moved hosts are re-placed between their new neighbours; the rest keep their ranks.
        for index in source where hosts.indices.contains(index) { meta[hosts[index].id]?.rank = .nan }
        hosts.move(fromOffsets: source, toOffset: destination)
        try commit(edited: [])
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
        let stored = StoredHosts(version: 2, hosts: hosts,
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

    /// Version 1 had only `hosts`; version 2 adds the sync bookkeeping, keyed by host id.
    /// (Jump hosts and forwards live in the host records themselves; old files decode
    /// without them.)
    private struct StoredHosts: Codable {
        var version: Int
        var hosts: [HostProfile]
        var meta: [String: Meta]?
        var tombstones: [String: Date]?
    }
}

extension HostProfile {
    /// This host with other forwards (the editor's unsaved ones, for the live panel).
    func with(forwards: [PortForward]) -> HostProfile {
        var copy = self
        copy.forwards = forwards
        return copy
    }
}
