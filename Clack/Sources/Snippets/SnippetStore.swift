import Foundation

/// Saved snippets, persisted as JSON in Application Support next to the hosts, kept
/// the way `HostStore` keeps hosts: the list in the user's order, plus what iCloud sync
/// needs (when each snippet was last edited, its rank, tombstones for deleted ones).
/// The bookkeeping is kept whether or not sync is on, so turning it on later merges.
@MainActor
final class SnippetStore: ObservableObject {
    @Published private(set) var snippets: [Snippet] = []

    /// Called after every change made on this device (not after `apply`), with the ids
    /// that changed. CloudSync pushes them.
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
        self.fileURL = directory.appendingPathComponent("snippets.json")
        self.clock = clock
        if let stored = try? Self.load(from: fileURL) {
            snippets = stored.snippets
            meta = Self.byUUID(stored.meta)
            tombstones = Self.byUUID(stored.tombstones)
        }
        var ranks = meta.mapValues(\.rank)
        _ = HostRanks.repair(order: snippets.map(\.id), ranks: &ranks)
        for snippet in snippets where meta[snippet.id] == nil {
            meta[snippet.id] = Meta(modified: .distantPast, rank: ranks[snippet.id]!, rankModified: .distantPast)
        }
        for stamp in meta.values { clock.observe(max(stamp.modified, stamp.rankModified)) }
        for date in tombstones.values { clock.observe(date) }
    }

    func snippet(id: UUID) -> Snippet? {
        snippets.first { $0.id == id }
    }

    /// By name (case-insensitive), for debug launch options.
    func snippet(named name: String) -> Snippet? {
        let needle = name.lowercased()
        return snippets.first { $0.title.lowercased() == needle }
    }

    private func transaction(_ change: () throws -> Void) throws {
        let before = (snippets, meta, tombstones)
        do {
            try change()
        } catch {
            (snippets, meta, tombstones) = before
            throw error
        }
    }

    /// Inserts (at the end) or replaces (by id), then saves.
    func save(_ snippet: Snippet) throws {
        try transaction {
            if let index = snippets.firstIndex(where: { $0.id == snippet.id }) {
                snippets[index] = snippet
            } else {
                snippets.append(snippet)
            }
            try commit(edited: [snippet.id])
        }
    }

    func delete(id: UUID) throws {
        try transaction {
            guard snippets.contains(where: { $0.id == id }) else { return }
            snippets.removeAll { $0.id == id }
            meta[id] = nil
            tombstones[id] = clock.tick()
            try commit(edited: [], also: [id])
        }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        try transaction {
            for index in source where snippets.indices.contains(index) { meta[snippets[index].id]?.rank = .nan }
            snippets.move(fromOffsets: source, toOffset: destination)
            try commit(edited: [])
        }
    }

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
        let changed = HostRanks.repair(order: snippets.map(\.id), ranks: &ranks)
        for id in changed {
            meta[id]?.rank = ranks[id]!
            meta[id]?.rankModified = now
        }
        return changed
    }

    // MARK: Sync

    /// This device's record for a snippet: the snippet, its tombstone, or nil if unknown.
    func record(for id: UUID) -> SnippetRecord? {
        if let snippet = snippet(id: id), let meta = meta[id] {
            return SnippetRecord(snippet: snippet, modified: meta.modified, rank: meta.rank, rankModified: meta.rankModified)
        }
        return tombstones[id].map(SnippetRecord.tombstone(at:))
    }

    /// Every id this device has a record for (snippets and tombstones).
    var recordIDs: Set<UUID> { Set(snippets.map(\.id)).union(tombstones.keys) }

    /// Takes merged records (from iCloud) as this device's own: adds, replaces and
    /// removes snippets, re-sorts by rank, saves. Doesn't call `onLocalChange`.
    func apply(_ records: [UUID: SnippetRecord]) {
        for (id, record) in records {
            clock.observe(max(record.modified, record.rankModified))
            if var snippet = record.snippet {
                snippet.id = id
                if let index = snippets.firstIndex(where: { $0.id == id }) {
                    snippets[index] = snippet
                } else {
                    snippets.append(snippet)
                }
                meta[id] = Meta(modified: record.modified, rank: record.rank, rankModified: record.rankModified)
                tombstones[id] = nil
            } else {
                snippets.removeAll { $0.id == id }
                meta[id] = nil
                tombstones[id] = record.modified
            }
        }
        guard !records.isEmpty else { return }
        let rankOf = meta.mapValues(\.rank)
        snippets.sort { a, b in
            let (ra, rb) = (rankOf[a.id] ?? 0, rankOf[b.id] ?? 0)
            return ra != rb ? ra < rb : a.id.uuidString < b.id.uuidString
        }
        do { try persist() } catch { NSLog("Clack: could not save synced snippets: %@", "\(error)") }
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
        let stored = StoredSnippets(version: 1, snippets: snippets,
                                    meta: Dictionary(uniqueKeysWithValues: meta.map { ($0.key.uuidString, $0.value) }),
                                    tombstones: Dictionary(uniqueKeysWithValues: tombstones.map { ($0.key.uuidString, $0.value) }))
        try encoder.encode(stored).write(to: fileURL, options: [.atomic, .completeFileProtection])
    }

    private static func load(from url: URL) throws -> StoredSnippets? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(StoredSnippets.self, from: Data(contentsOf: url))
    }

    private static func byUUID<V>(_ values: [String: V]) -> [UUID: V] {
        Dictionary(uniqueKeysWithValues: values.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }

    private struct StoredSnippets: Codable {
        var version: Int
        var snippets: [Snippet]
        var meta: [String: Meta]
        var tombstones: [String: Date]
    }
}
