import Foundation
import ClackTransport

/// Saved hosts, persisted as JSON in Application Support. Holds no secrets:
/// passwords and private keys are in the Keychain (see `CredentialStore`).
@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [HostProfile] = []

    private let fileURL: URL

    init(directory: URL = HostStore.defaultDirectory) {
        self.fileURL = directory.appendingPathComponent("hosts.json")
        self.hosts = (try? Self.load(from: fileURL)) ?? []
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
        try persist()
    }

    /// Adds a new host right after `id` (at the end if there is no such host), then saves.
    func insert(_ host: HostProfile, after id: UUID) throws {
        if let index = hosts.firstIndex(where: { $0.id == id }) {
            hosts.insert(host, at: index + 1)
        } else {
            hosts.append(host)
        }
        try persist()
    }

    func delete(id: UUID) throws {
        hosts.removeAll { $0.id == id }
        try persist()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        hosts.move(fromOffsets: source, toOffset: destination)
        try persist()
    }

    private func persist() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(StoredHosts(version: 1, hosts: hosts))
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
    }

    private static func load(from url: URL) throws -> [HostProfile] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(StoredHosts.self, from: data).hosts
    }

    private struct StoredHosts: Codable {
        var version: Int
        var hosts: [HostProfile]
    }
}
