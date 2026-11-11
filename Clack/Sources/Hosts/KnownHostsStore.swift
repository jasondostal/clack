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
final class KnownHostsStore: @unchecked Sendable {
    static let shared = KnownHostsStore()

    private let fileURL: URL
    private let lock = NSLock()
    private var entries: [String: HostKey]

    init(directory: URL = HostStore.defaultDirectory) {
        self.fileURL = directory.appendingPathComponent("known_hosts.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: HostKey].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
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
        return snapshot.map { name, key in
            let (hostname, port) = Self.parseEntryName(name)
            return KnownHostEntry(hostname: hostname, port: port, key: key)
        }
        .sorted { ($0.hostname, $0.port) < ($1.hostname, $1.port) }
    }

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    func key(hostname: String, port: Int) -> HostKey? {
        lock.withLock { entries[Self.entryName(hostname: hostname, port: port)] }
    }

    func decision(presented: HostKey, hostname: String, port: Int) -> HostKeyDecision {
        HostKeyDecision.decide(presented: presented, known: key(hostname: hostname, port: port))
    }

    func trust(_ key: HostKey, hostname: String, port: Int) throws {
        try lock.withLock {
            entries[Self.entryName(hostname: hostname, port: port)] = key
            try write(entries)
        }
    }

    func forget(hostname: String, port: Int) throws {
        try lock.withLock {
            entries[Self.entryName(hostname: hostname, port: port)] = nil
            try write(entries)
        }
    }

    /// Called with `lock` held so writes land in the order the changes were made.
    private func write(_ snapshot: [String: HostKey]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: fileURL, options: [.atomic])
    }
}
