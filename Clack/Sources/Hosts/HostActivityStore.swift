import ClackRex
import Foundation

/// A saved host may remember the last Rex pane it actually opened. Only
/// opaque IDs go into local activity, never a label, screen or access ticket.
struct RexLocation: Codable, Equatable {
    let session: UUID
    let block: UUID

    init?(_ pane: RexPane) {
        guard pane.sessionID.hasPrefix("session:"), pane.id.hasPrefix("block:"),
              let session = UUID(uuidString: String(pane.sessionID.dropFirst(8))),
              let block = UUID(uuidString: String(pane.id.dropFirst(6))) else { return nil }
        self.session = session
        self.block = block
    }
}

/// When each saved host was last connected, kept next to hosts.json in its own file
/// (host-activity.json, keyed by host id) so HostProfile and its format stay as they are.
@MainActor
final class HostActivityStore: ObservableObject {
    @Published private(set) var lastConnected: [UUID: Date] = [:]

    private(set) var lastRexPane: [UUID: RexLocation] = [:]
    private let fileURL: URL

    init(directory: URL = HostStore.defaultDirectory) {
        fileURL = directory.appendingPathComponent("host-activity.json")
        if let stored = try? Self.load(from: fileURL) {
            lastConnected = Self.byID(stored.lastConnected)
            lastRexPane = Self.byID(stored.rexPanes ?? [:])
        }
    }

    func lastConnected(_ hostID: UUID) -> Date? { lastConnected[hostID] }

    /// A session to the host got as far as running.
    func markConnected(_ hostID: UUID, at date: Date = Date(), rexPane: RexPane? = nil) {
        // “Open with” can use SSH, Mosh and Rex from one saved host.
        // A successful SSH/Mosh login leaves the Rex shortcut intact.
        if let rexPane { lastRexPane[hostID] = RexLocation(rexPane) }
        lastConnected[hostID] = date
        persist()
    }

    /// A switch to an attached tab is a visit, not a fresh login.
    func markViewed(_ pane: RexPane, on hostID: UUID) {
        guard lastConnected[hostID] != nil, let location = RexLocation(pane),
              location != lastRexPane[hostID] else { return }
        lastRexPane[hostID] = location
        persist()
    }

    func forget(_ hostID: UUID) {
        lastRexPane[hostID] = nil
        guard lastConnected.removeValue(forKey: hostID) != nil else { return }
        persist()
    }

    /// Drops entries for hosts that no longer exist.
    func prune(keeping ids: Set<UUID>) {
        let before = lastConnected.count
        lastRexPane = lastRexPane.filter { ids.contains($0.key) }
        lastConnected = lastConnected.filter { ids.contains($0.key) }
        if lastConnected.count != before { persist() }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let stored = Stored(version: 1, lastConnected: Dictionary(uniqueKeysWithValues:
                lastConnected.map { ($0.key.uuidString, $0.value) }),
                rexPanes: lastRexPane.isEmpty ? nil : Dictionary(uniqueKeysWithValues:
                    lastRexPane.map { ($0.key.uuidString, $0.value) }))
            try encoder.encode(stored).write(to: fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            NSLog("Clack: could not save host activity: %@", "\(error)")
        }
    }

    private static func load(from url: URL) throws -> Stored {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Stored.self, from: Data(contentsOf: url))
    }

    private static func byID<T>(_ values: [String: T]) -> [UUID: T] {
        values.reduce(into: [:]) { result, pair in
            if let id = UUID(uuidString: pair.key) { result[id] = pair.value }
        }
    }

    private struct Stored: Codable {
        var version: Int
        var lastConnected: [String: Date]
        var rexPanes: [String: RexLocation]?
    }
}

/// "Just now", "4 min ago", "2 h ago", "Yesterday", "3 days ago", then the date.
enum LastConnectedText {
    static func describe(_ date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date else { return "Never connected" }
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "Just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600)) h ago" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return "Yesterday" }
        if days < 7 { return "\(days) days ago" }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}
