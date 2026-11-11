import Foundation
import ClackTransport

/// What to do about the key a server presented, given what we stored before.
enum HostKeyDecision: Equatable {
    /// Same key as last time: connect without asking.
    case trusted
    /// Never connected to this host:port before: ask (trust on first use).
    case unknown
    /// The key differs from the one trusted before: warn, default to not connecting.
    case changed(previous: HostKey)

    static func decide(presented: HostKey, known: HostKey?) -> HostKeyDecision {
        guard let known else { return .unknown }
        return known == presented ? .trusted : .changed(previous: known)
    }
}

/// One trusted server key, as listed in the known hosts screen.
struct KnownHostEntry: Identifiable, Equatable {
    var hostname: String
    var port: Int
    var key: HostKey
    var id: String { KnownHostsStore.entryName(hostname: hostname, port: port) }
}

/// Trusted server keys, host:port -> HostKey, persisted as JSON in Application
/// Support. Public keys are not secret, so this is not in the Keychain.
/// Thread-safe: the host key validator calls it from the transport's task.
///
/// For iCloud sync it also keeps when each key was trusted and when each host was
/// forgotten. The merge rules are in `PinRecord` (SyncModel.swift); in short, a key
/// pinned on this device is never replaced by one from iCloud.
final class KnownHostsStore: @unchecked Sendable {
    static let shared = KnownHostsStore()

    /// Posted (on any thread) after any change, made here or arriving from iCloud.
    static let didChange = Notification.Name("KnownHostsStore.didChange")

    let clock: SyncClock
    private let fileURL: URL
    private let lock = NSLock()
    private var entries: [String: Pin]
    private var forgotten: [String: Date]
    private var changeHandler: (@Sendable (String) -> Void)?

    struct Pin: Codable, Equatable {
        var algorithm: String
        var fingerprint: String
        /// When it was trusted (nil for keys trusted before sync existed).
        var modified: Date?

        var key: HostKey { HostKey(algorithm: algorithm, fingerprint: fingerprint) }
    }

    init(directory: URL = HostStore.defaultDirectory, clock: SyncClock = SyncClock()) {
        self.fileURL = directory.appendingPathComponent("known_hosts.json")
        self.clock = clock
        entries = [:]
        forgotten = [:]
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            entries = stored.entries
            forgotten = stored.forgotten
        } else if let legacy = try? JSONDecoder().decode([String: HostKey].self, from: data) {
            // Version 1: a plain host:port -> key map.
            entries = legacy.mapValues { Pin(algorithm: $0.algorithm, fingerprint: $0.fingerprint, modified: nil) }
        }
        for date in entries.values.compactMap(\.modified) + Array(forgotten.values) { clock.observe(date) }
    }

    /// Called (on any thread) with the entry name after a trust or forget made on this device.
    func onLocalChange(_ handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { changeHandler = handler }
    }

    static func entryName(hostname: String, port: Int) -> String {
        // Same shape as OpenSSH: bare name on 22, [name]:port otherwise.
        let name = hostname.lowercased()
        return port == 22 ? name : "[\(name)]:\(port)"
    }

    /// Inverse of `entryName`: "name" is port 22, "[name]:port" anything else.
    static func parseEntryName(_ entry: String) -> (hostname: String, port: Int) {
        if entry.hasPrefix("["), let close = entry.range(of: "]:", options: .backwards),
           let port = Int(entry[close.upperBound...]) {
            return (String(entry[entry.index(after: entry.startIndex)..<close.lowerBound]), port)
        }
        return (entry, 22)
    }

    /// Every trusted key, sorted by hostname then port.
    func all() -> [KnownHostEntry] {
        let snapshot = lock.withLock { entries }
        return snapshot.map { name, pin in
            let (hostname, port) = Self.parseEntryName(name)
            return KnownHostEntry(hostname: hostname, port: port, key: pin.key)
        }
        .sorted { ($0.hostname, $0.port) < ($1.hostname, $1.port) }
    }

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    func key(hostname: String, port: Int) -> HostKey? {
        lock.withLock { entries[Self.entryName(hostname: hostname, port: port)]?.key }
    }

    func decision(presented: HostKey, hostname: String, port: Int) -> HostKeyDecision {
        HostKeyDecision.decide(presented: presented, known: key(hostname: hostname, port: port))
    }

    func trust(_ key: HostKey, hostname: String, port: Int) throws {
        let name = Self.entryName(hostname: hostname, port: port)
        let handler = try lock.withLock { () -> (@Sendable (String) -> Void)? in
            entries[name] = Pin(algorithm: key.algorithm, fingerprint: key.fingerprint, modified: clock.tick())
            forgotten[name] = nil
            try write()
            return changeHandler
        }
        handler?(name)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func forget(hostname: String, port: Int) throws {
        let name = Self.entryName(hostname: hostname, port: port)
        let handler = try lock.withLock { () -> (@Sendable (String) -> Void)? in
            guard entries.removeValue(forKey: name) != nil else { return nil }
            forgotten[name] = clock.tick()
            try write()
            return changeHandler
        }
        handler?(name)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    // MARK: Sync

    /// Every entry name this device has a record for (pins and forgets).
    func recordNames() -> Set<String> {
        lock.withLock { Set(entries.keys).union(forgotten.keys) }
    }

    func record(for name: String) -> PinRecord? {
        lock.withLock {
            if let pin = entries[name] {
                return PinRecord(entry: name, key: pin.key, modified: pin.modified ?? .distantPast)
            }
            return forgotten[name].map { PinRecord(entry: name, key: nil, modified: $0) }
        }
    }

    /// Takes the outcome of merging with iCloud (`PinMerge`) as this device's own:
    /// a record with a key pins it, one without is a forget, nil drops the name.
    /// Doesn't call the local-change handler.
    func apply(_ records: [String: PinRecord?]) {
        guard !records.isEmpty else { return }
        lock.withLock {
            for (name, record) in records {
                guard let record else {
                    entries[name] = nil
                    forgotten[name] = nil
                    continue
                }
                clock.observe(record.modified)
                if let key = record.key {
                    entries[name] = Pin(algorithm: key.algorithm, fingerprint: key.fingerprint, modified: record.modified)
                    forgotten[name] = nil
                } else {
                    entries[name] = nil
                    forgotten[name] = record.modified
                }
            }
            do { try write() } catch { NSLog("Clack: could not save synced known hosts: %@", "\(error)") }
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Drops forgets older than the sync lifetime. Returns their names.
    @discardableResult
    func purgeForgotten(now: Date) -> Set<String> {
        lock.withLock {
            let expired = Set(forgotten.filter { SyncRules.isExpired(deletedAt: $0.value, now: now) }.keys)
            guard !expired.isEmpty else { return [] }
            for name in expired { forgotten[name] = nil }
            try? write()
            return expired
        }
    }

    /// Called with `lock` held so writes land in the order the changes were made.
    private func write() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Stored(version: 2, entries: entries, forgotten: forgotten))
            .write(to: fileURL, options: [.atomic])
    }

    /// Version 1 was a bare `[String: HostKey]`; version 2 adds times and forgets.
    private struct Stored: Codable {
        var version: Int
        var entries: [String: Pin]
        var forgotten: [String: Date]
    }
}
