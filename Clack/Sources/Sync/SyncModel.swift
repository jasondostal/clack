import CryptoKit
import Foundation
import ClackTransport

// The records Clack keeps in iCloud key-value storage, and the merge rules for them.
// Everything here is pure (no store, no clock) so each rule is unit-tested directly.
//
// Layout: one key per record, never one blob for a whole list, so two devices editing
// different hosts never overwrite each other.
//
//   host.<uuid>        a saved host, or its tombstone              ~0.3–1 KB
//   pin.<hash>         a trusted server key (known host), or its   ~0.2 KB
//                      tombstone; the hash is of "name" / "[name]:port" because
//                      keys are limited to 64 bytes
//   set.<name>         one app setting                             ~0.1 KB
//   snip.<uuid>        a snippet, or its tombstone (SnippetSync.swift)  ~0.2–4.5 KB
//
// Every record carries `v` (format version) and a modified time. A record with a
// newer `v` than this build understands, or one that doesn't decode, is left alone:
// never merged and never overwritten, so an older build can't damage a newer one's data.

enum SyncKeys {
    static let hostPrefix = "host."
    static let pinPrefix = "pin."
    static let settingPrefix = "set."

    static func host(_ id: UUID) -> String { hostPrefix + id.uuidString.lowercased() }

    static func hostID(_ key: String) -> UUID? {
        guard key.hasPrefix(hostPrefix) else { return nil }
        return UUID(uuidString: String(key.dropFirst(hostPrefix.count)))
    }

    /// 128 bits of SHA-256 of the entry name: "pin." + 32 hex = 36 bytes.
    static func pin(_ entry: String) -> String {
        let digest = SHA256.hash(data: Data(entry.utf8))
        return pinPrefix + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func setting(_ name: String) -> String { settingPrefix + name }
}

enum SyncRules {
    /// Deletes are remembered this long, then forgotten. A device that comes back
    /// online after longer than this, still holding a host deleted elsewhere, puts it back.
    static let tombstoneLifetime: TimeInterval = 90 * 86400
    static let recordVersion = 1

    static func isExpired(deletedAt date: Date, now: Date) -> Bool {
        now.timeIntervalSince(date) > tombstoneLifetime
    }
}

/// Stable JSON for records: sorted keys, so equal records encode to equal bytes and a
/// tie between two different records is broken the same way on every device.
enum SyncCoding {
    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Encoding these value types can't fail.
        return (try? encoder.encode(value)) ?? Data()
    }

    /// nil for anything that doesn't decode or is from a newer format.
    static func decode<T: Decodable & VersionedRecord>(_ type: T.Type, from data: Data?) -> T? {
        guard let data, let record = try? JSONDecoder().decode(T.self, from: data),
              record.v <= SyncRules.recordVersion else { return nil }
        return record
    }

    /// True when the data is present but not ours to touch (newer format or garbage).
    static func isForeign<T: Decodable & VersionedRecord>(_ type: T.Type, _ data: Data?) -> Bool {
        data != nil && decode(type, from: data) == nil
    }

    static func lessThan(_ a: Data, _ b: Data) -> Bool { a.lexicographicallyPrecedes(b) }
}

protocol VersionedRecord { var v: Int { get } }

/// A clock for record stamps that never runs backwards relative to anything it has
/// seen: a change made here after a remote change arrived is stamped later than it,
/// even if the other device's clock runs ahead. (A hybrid of wall time and the
/// largest stamp observed; ties are broken by content.)
final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date
    private let wall: @Sendable () -> Date

    init(wall: @escaping @Sendable () -> Date = { Date() }) {
        self.wall = wall
        last = .distantPast
    }

    func tick() -> Date {
        lock.withLock {
            let now = wall()
            last = now > last ? now : last.addingTimeInterval(0.001)
            return last
        }
    }

    func observe(_ date: Date) {
        lock.withLock { if date > last { last = date } }
    }

    var now: Date { wall() }
}

// MARK: - Hosts

/// One host in the cloud store: the profile (nil once deleted), when it was last
/// edited (or deleted), and its place in the list.
///
/// Merge (both directions, so every device converges on the same record):
/// - Content: the later `modified` wins; a delete is content, so an edit made after
///   a delete brings the host back, and a delete after an edit removes it. Same
///   instant: a delete wins over an edit; two different edits are ordered by bytes.
/// - Order: hosts carry a `rank` (the list is sorted by rank, then id) stamped
///   separately (`rankModified`), so moving a host on one device and editing it on
///   another both survive. A reorder never brings back a deleted host.
///
/// Fields added to a host later (jump host, forwards, group) are optional, left out of
/// the JSON when unset (so a host without them encodes byte for byte as before), and
/// don't raise `v`: an older build still reads and merges the host, just without the
/// new field, and if it edits that host its record (without the field) is the later
/// edit and wins. Raising `v` instead would make older builds leave the whole host alone.
struct HostRecord: Codable, Equatable, VersionedRecord {
    var v: Int = SyncRules.recordVersion
    var host: HostProfile?
    var modified: Date
    var rank: Double
    var rankModified: Date

    var isDeleted: Bool { host == nil }

    static func tombstone(at date: Date) -> HostRecord {
        HostRecord(host: nil, modified: date, rank: 0, rankModified: date)
    }
}

enum HostMerge {
    static func merge(_ a: HostRecord?, _ b: HostRecord?) -> HostRecord? {
        guard let a else { return b }
        guard let b else { return a }
        let winner = contentWinner(a, b)
        guard !winner.isDeleted else { return HostRecord.tombstone(at: winner.modified) }
        let loser = winner == a ? b : a
        var merged = winner
        if !loser.isDeleted, laterRank(loser, than: winner) {
            merged.rank = loser.rank
            merged.rankModified = loser.rankModified
        }
        return merged
    }

    private static func contentWinner(_ a: HostRecord, _ b: HostRecord) -> HostRecord {
        if a.modified != b.modified { return a.modified > b.modified ? a : b }
        if a.isDeleted != b.isDeleted { return a.isDeleted ? a : b }
        return SyncCoding.lessThan(SyncCoding.encode(a.host), SyncCoding.encode(b.host)) ? b : a
    }

    private static func laterRank(_ a: HostRecord, than b: HostRecord) -> Bool {
        if a.rankModified != b.rankModified { return a.rankModified > b.rankModified }
        return a.rank > b.rank
    }
}

/// Keeps host ranks strictly increasing in list order while changing as few as
/// possible (so a move touches one record, not the whole list).
enum HostRanks {
    /// Smallest gap kept between neighbours before the whole list is renumbered.
    static let minimumGap = 1e-6

    /// `order` is the list as it should be; `ranks` what each host had (nil = new).
    /// Returns the ids whose rank was set or changed.
    static func repair(order: [UUID], ranks: inout [UUID: Double]) -> Set<UUID> {
        let current = order.map { ranks[$0] }
        let keep = longestIncreasing(current)
        var changed = Set<UUID>()
        var index = 0
        while index < order.count {
            if keep.contains(index) { index += 1; continue }
            // A run of hosts to place, between the kept neighbours (or the ends).
            var end = index
            while end < order.count, !keep.contains(end) { end += 1 }
            let count = end - index
            let low = index > 0 ? ranks[order[index - 1]]! : nil
            let high = end < order.count ? current[end]! : nil
            let (start, step): (Double, Double)
            switch (low, high) {
            case let (low?, high?): step = (high - low) / Double(count + 1); start = low + step
            case let (low?, nil): step = 1; start = low + 1
            case let (nil, high?): step = 1; start = high - Double(count)
            case (nil, nil): step = 1; start = 0
            }
            guard step >= minimumGap, start.isFinite, (start + step * Double(count)).isFinite else {
                return renumber(order: order, ranks: &ranks)
            }
            for offset in 0..<count {
                let id = order[index + offset]
                let rank = start + step * Double(offset)
                if ranks[id] != rank { ranks[id] = rank; changed.insert(id) }
            }
            index = end
        }
        return changed
    }

    private static func renumber(order: [UUID], ranks: inout [UUID: Double]) -> Set<UUID> {
        var changed = Set<UUID>()
        for (index, id) in order.enumerated() where ranks[id] != Double(index) {
            ranks[id] = Double(index)
            changed.insert(id)
        }
        return changed
    }

    /// Indices of a longest strictly increasing subsequence of the present values
    /// (gaps between kept values must leave room, which `repair` checks).
    static func longestIncreasing(_ values: [Double?]) -> Set<Int> {
        let n = values.count
        var length = [Int](repeating: 0, count: n)
        var previous = [Int](repeating: -1, count: n)
        var best = -1
        for i in 0..<n {
            guard let value = values[i], value.isFinite else { continue }
            length[i] = 1
            for j in 0..<i {
                guard let other = values[j], length[j] > 0, other < value,
                      // Room for the hosts between j and i that won't be kept.
                      (value - other) / Double(i - j) >= minimumGap else { continue }
                if length[j] + 1 > length[i] { length[i] = length[j] + 1; previous[i] = j }
            }
            if best < 0 || length[i] > length[best] { best = i }
        }
        var keep = Set<Int>()
        var cursor = best
        while cursor >= 0 { keep.insert(cursor); cursor = previous[cursor] }
        return keep
    }
}

// MARK: - Known hosts

/// One trusted server key in the cloud store (nil key once forgotten).
///
/// Known hosts are a security list, so they don't merge like the others. The rules,
/// from the point of view of one device deciding what to do with what it pulled:
///
/// 1. Union. A pin this device doesn't have is adopted: it was trusted (checked by
///    the user, trust on first use) on one of the user's own devices, which is as good
///    as trusting it here, and better than asking again with no reference.
/// 2. A local pin is never replaced by a remote one. If two devices hold different
///    keys for the same host:port, each keeps its own, whatever the timestamps say.
///    The next connection from the device holding the old key shows the existing
///    "host key changed" warning, and the user decides there. Syncing must never be a
///    way to swap the key a device checks against without the user seeing it.
/// 3. A remote forget is honoured when it is newer than the local pin: it can only
///    make this device ask again (trust on first use), never trust something new.
///    A local pin newer than the remote forget is kept (and put back in the store).
/// 4. What goes up to the store is last-writer-wins: it decides what a device with no
///    pin of its own adopts, and devices that have one ignore it (rule 2).
struct PinRecord: Codable, Equatable, VersionedRecord {
    var v: Int = SyncRules.recordVersion
    /// "name" or "[name]:port", as in `KnownHostsStore.entryName`.
    var entry: String
    var key: HostKey?
    var modified: Date

    var isForgotten: Bool { key == nil }
}

enum PinMerge {
    struct Outcome: Equatable {
        /// What this device should now hold (nil = no pin and no tombstone).
        var local: PinRecord?
        /// What to write to the store (nil = leave it).
        var push: PinRecord?
    }

    static func resolve(local: PinRecord?, remote: PinRecord?) -> Outcome {
        switch (local, remote) {
        case (nil, nil):
            return Outcome(local: nil, push: nil)
        case (nil, let remote?):
            // Rule 1: adopt a pin; a remote forget of something we don't have is nothing to do.
            return Outcome(local: remote.isForgotten ? nil : remote, push: nil)
        case (let local?, nil):
            // A forget only needs writing over a pin; the store may also have dropped
            // it to make room, and writing it back would undo that.
            return Outcome(local: local, push: local.isForgotten ? nil : local)
        case (let local?, let remote?):
            switch (local.isForgotten, remote.isForgotten) {
            case (false, false):
                // Rule 2: keep ours. Rule 4: the store holds the newer of the two.
                return Outcome(local: local, push: local.modified > remote.modified && local.key != remote.key
                               ? local : nil)
            case (false, true):
                // Rule 3.
                return remote.modified > local.modified
                    ? Outcome(local: nil, push: nil)
                    : Outcome(local: local, push: local)
            case (true, false):
                // We forgot it; a pin made elsewhere since is adopted (rule 1), an older one
                // is overwritten by our forget.
                return remote.modified > local.modified
                    ? Outcome(local: remote, push: nil)
                    : Outcome(local: local, push: local)
            case (true, true):
                return local.modified > remote.modified
                    ? Outcome(local: local, push: local)
                    : Outcome(local: local, push: nil)
            }
        }
    }
}

// MARK: - Settings

enum SettingValue: Codable, Equatable {
    case bool(Bool)
    case double(Double)
    case string(String)
}

/// One setting: per-key last writer wins.
struct SettingRecord: Codable, Equatable, VersionedRecord {
    var v: Int = SyncRules.recordVersion
    var value: SettingValue
    var modified: Date
}

enum SettingMerge {
    static func merge(_ a: SettingRecord?, _ b: SettingRecord?) -> SettingRecord? {
        guard let a else { return b }
        guard let b else { return a }
        if a.modified != b.modified { return a.modified > b.modified ? a : b }
        return SyncCoding.lessThan(SyncCoding.encode(a.value), SyncCoding.encode(b.value)) ? b : a
    }
}
