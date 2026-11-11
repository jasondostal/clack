import Foundation

/// When each saved host was last connected, kept next to hosts.json in its own file
/// (host-activity.json, keyed by host id) so HostProfile and its format stay as they are.
@MainActor
final class HostActivityStore: ObservableObject {
    @Published private(set) var lastConnected: [UUID: Date] = [:]

    private let fileURL: URL

    init(directory: URL = HostStore.defaultDirectory) {
        fileURL = directory.appendingPathComponent("host-activity.json")
        lastConnected = (try? Self.load(from: fileURL)) ?? [:]
    }

    func lastConnected(_ hostID: UUID) -> Date? { lastConnected[hostID] }

    /// A session to the host got as far as running.
    func markConnected(_ hostID: UUID, at date: Date = Date()) {
        lastConnected[hostID] = date
        persist()
    }

    func forget(_ hostID: UUID) {
        guard lastConnected.removeValue(forKey: hostID) != nil else { return }
        persist()
    }

    /// Drops entries for hosts that no longer exist.
    func prune(keeping ids: Set<UUID>) {
        let before = lastConnected.count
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
                lastConnected.map { ($0.key.uuidString, $0.value) }))
            try encoder.encode(stored).write(to: fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            NSLog("Clack: could not save host activity: %@", "\(error)")
        }
    }

    private static func load(from url: URL) throws -> [UUID: Date] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stored = try decoder.decode(Stored.self, from: Data(contentsOf: url))
        return Dictionary(uniqueKeysWithValues: stored.lastConnected.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
    }

    private struct Stored: Codable {
        var version: Int
        var lastConnected: [String: Date]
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
