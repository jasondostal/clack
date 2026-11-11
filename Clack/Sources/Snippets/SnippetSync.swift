import Foundation

// Snippets in iCloud key-value storage: one key per snippet, merged exactly like hosts
// (SyncModel.swift): content is last-writer-wins with tombstones, order is a rank
// stamped separately, so a move on one device and an edit on another both survive.
//
//   snip.<uuid>        a snippet, or its tombstone                 ~0.2–4.5 KB
//
// Snippets get their own share of the store (`CloudLimits.snippetByteBudget`), so a
// pile of long snippets can never leave the hosts without room. They merge after
// hosts, known hosts and settings, so near the limit those are written first.

extension SyncKeys {
    static let snippetPrefix = "snip."

    static func snippet(_ id: UUID) -> String { snippetPrefix + id.uuidString.lowercased() }

    static func snippetID(_ key: String) -> UUID? {
        guard key.hasPrefix(snippetPrefix) else { return nil }
        return UUID(uuidString: String(key.dropFirst(snippetPrefix.count)))
    }
}

extension CloudLimits {
    /// The most of Clack's budget that snippets (and their tombstones) may use. A
    /// snippet that doesn't fit stays on this device and the sync status says so.
    static let snippetByteBudget = 200_000
    static let snippetKeyBudget = 200
}

/// One snippet in the cloud store: the snippet (nil once deleted), when it was last
/// edited (or deleted), and its place in the list. Same rules as `HostRecord`.
struct SnippetRecord: Codable, Equatable, VersionedRecord {
    var v: Int = SyncRules.recordVersion
    var snippet: Snippet?
    var modified: Date
    var rank: Double
    var rankModified: Date

    var isDeleted: Bool { snippet == nil }

    static func tombstone(at date: Date) -> SnippetRecord {
        SnippetRecord(snippet: nil, modified: date, rank: 0, rankModified: date)
    }
}

/// `HostMerge`'s rules, for snippets: the later edit (or delete) wins the content, a
/// delete wins a tie, two edits at the same instant are ordered by their bytes; the
/// later reorder wins the rank, and a reorder never brings back a deleted snippet.
enum SnippetMerge {
    static func merge(_ a: SnippetRecord?, _ b: SnippetRecord?) -> SnippetRecord? {
        guard let a else { return b }
        guard let b else { return a }
        let winner = contentWinner(a, b)
        guard !winner.isDeleted else { return SnippetRecord.tombstone(at: winner.modified) }
        let loser = winner == a ? b : a
        var merged = winner
        if !loser.isDeleted, laterRank(loser, than: winner) {
            merged.rank = loser.rank
            merged.rankModified = loser.rankModified
        }
        return merged
    }

    private static func contentWinner(_ a: SnippetRecord, _ b: SnippetRecord) -> SnippetRecord {
        if a.modified != b.modified { return a.modified > b.modified ? a : b }
        if a.isDeleted != b.isDeleted { return a.isDeleted ? a : b }
        return SyncCoding.lessThan(SyncCoding.encode(a.snippet), SyncCoding.encode(b.snippet)) ? b : a
    }

    private static func laterRank(_ a: SnippetRecord, than b: SnippetRecord) -> Bool {
        if a.rankModified != b.rankModified { return a.rankModified > b.rankModified }
        return a.rank > b.rank
    }
}

/// One merge of the snippets with the store (CloudSync calls it in each pass).
@MainActor
enum SnippetSyncPass {
    /// `ids`: just these (a change made here); nil: every snippet here and in the store.
    /// `joining`: the first merge on this device: its snippets the store lacks go after
    /// the store's own instead of interleaving.
    static func merge(_ store: SnippetStore, ids: Set<UUID>?, joining: Bool, writer: inout Writer) {
        let remoteIDs = Set(writer.keys.compactMap(SyncKeys.snippetID))
        let candidates = ids ?? store.recordIDs.union(remoteIDs)
        var toApply: [UUID: SnippetRecord] = [:]
        var toPush: [UUID: SnippetRecord] = [:]
        var remoteLive = false
        var localOnly: [UUID] = []
        for id in candidates {
            let data = writer.data(SyncKeys.snippet(id))
            if SyncCoding.isForeign(SnippetRecord.self, data) { continue }
            let remote = SyncCoding.decode(SnippetRecord.self, from: data)
            let local = store.record(for: id)
            if remote?.isDeleted == false { remoteLive = true }
            if remote == nil, local?.isDeleted == false { localOnly.append(id) }
            guard let merged = SnippetMerge.merge(local, remote) else { continue }
            if merged != local, !(local == nil && merged.isDeleted) { toApply[id] = merged }
            if merged != remote, !(remote == nil && merged.isDeleted) { toPush[id] = merged }
        }
        if joining, remoteLive, !localOnly.isEmpty {
            let remoteMax = remoteIDs
                .compactMap { SyncCoding.decode(SnippetRecord.self, from: writer.data(SyncKeys.snippet($0))) }
                .filter { !$0.isDeleted }.map(\.rank).max() ?? 0
            let order = store.snippets.map(\.id).filter(localOnly.contains)
            let stamp = store.clock.tick()
            for (offset, id) in order.enumerated() {
                guard var record = toPush[id] ?? store.record(for: id) else { continue }
                record.rank = remoteMax + Double(offset + 1)
                record.rankModified = stamp
                toApply[id] = record
                toPush[id] = record
            }
        }
        store.apply(toApply)
        for (id, record) in toPush.sorted(by: { !$0.value.isDeleted && $1.value.isDeleted }) {
            writer.write(SyncCoding.encode(record), forKey: SyncKeys.snippet(id))
        }
    }
}
