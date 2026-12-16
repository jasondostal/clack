import Foundation
import Security
import ClackMosh
import ClackTransport

// Where suspended sessions are kept. Two halves, as ClackMosh's Resume.swift asks:
// - the secret (session key and the sequence-number floors) in the Keychain, one item per
//   session, written and read only by the mosh library through `MoshResumeStore`;
// - the rest (the library's snapshot, plus what the app needs to show and reopen it) in a
//   file per session in Application Support, under data protection, not backed up.
//
// Resume secrets never leave this device: the items are ThisDeviceOnly and explicitly not
// synchronizable, whatever the app's iCloud Keychain setting does for keys and passwords.
// Two devices resuming one session would reuse AES-OCB nonces with the same key.

/// A suspended session as the app keeps it: everything but the secret.
struct SuspendedSession: Codable, Equatable, Identifiable, Sendable {
    static let currentVersion = 1

    enum Reason: String, Codable, Sendable {
        /// The app went to the background (iOS may then have ended it).
        case background
        /// The app was being terminated while the session was on screen (e.g. swiped away
        /// in the app switcher): kept, but not reopened by itself at the next launch.
        case quit
    }

    var version = Self.currentVersion
    /// The session's id: names its Keychain item too.
    var id: UUID
    /// What it was opened to, for the cards and for a fresh login ("Log in again").
    var host: HostProfile
    /// True for a saved host (a fresh login may save a typed password), false for quick connect.
    var isSavedHost: Bool
    var title: String
    var suspendedAt: Date
    var reason: Reason
    /// Reopen it at the next cold launch without asking (cleared once that was tried).
    var autoResume: Bool
    /// The screen when it was suspended (shown while it reconnects after a cold launch).
    var preview: ScreenPreview?
    /// The carrier's snapshot (opaque here) and the server's screen size in it.
    var snapshot: Data
    var cols: Int
    var rows: Int
    /// Its position among the sessions open when it was suspended, and whether it was the
    /// one on screen (several can be open; after a cold launch they come back in this
    /// order, that one on screen). nil in records from before there could be several.
    var order: Int? = nil
    var wasOnScreen: Bool? = nil

    var endpoint: String { HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username) }
}

/// What the resume coordinator needs from storage (a fake in tests).
protocol ResumeStorage: AnyObject, Sendable {
    func save(_ record: SuspendedSession) throws
    /// Newest first. Files that can't be read are deleted (and their secrets).
    func records() -> [SuspendedSession]
    func record(id: UUID) -> SuspendedSession?
    /// The snapshot file only: a resumed session goes on using its secret.
    func deleteRecord(id: UUID)
    /// The snapshot file and the secret: the session is over, or abandoned.
    func forget(id: UUID)
    /// Deletes secrets that have no snapshot file and are not in `inUse` (left behind by
    /// a process that died between steps).
    func forgetOrphans(inUse: Set<UUID>)
}

/// The app's storage: `KeychainResumeStore` and `SuspendedSessionIndex`.
final class ResumeVault: ResumeStorage, @unchecked Sendable {
    static let live = ResumeVault(secrets: .shared, index: SuspendedSessionIndex())

    let secrets: KeychainResumeStore
    let index: SuspendedSessionIndex

    init(secrets: KeychainResumeStore, index: SuspendedSessionIndex) {
        self.secrets = secrets
        self.index = index
    }

    func save(_ record: SuspendedSession) throws { try index.save(record) }

    func records() -> [SuspendedSession] {
        let (records, unreadable) = index.all()
        for id in unreadable { forget(id: id) }
        return records
    }

    func record(id: UUID) -> SuspendedSession? { index.load(id: id) }

    func deleteRecord(id: UUID) { index.delete(id: id) }

    func forget(id: UUID) {
        index.delete(id: id)
        do { try secrets.delete(sessionID: id) } catch {
            NSLog("Clack: could not delete a resume secret: %@", "\(error)")
        }
    }

    func forgetOrphans(inUse: Set<UUID>) {
        let kept = Set(index.ids())
        let stored = (try? secrets.sessionIDs()) ?? []
        for id in stored where !kept.contains(id) && !inUse.contains(id) {
            try? secrets.delete(sessionID: id)
        }
    }
}

// MARK: - Keychain

/// Resume secrets in the Keychain: one generic-password item per session (account = the
/// session id), AfterFirstUnlockThisDeviceOnly (a resume right after a reboot needs the
/// phone unlocked once, which opening the app implies) and never synchronizable. Every
/// call is synchronous and returns once the Keychain has the change, so it is safe to call
/// from the mosh transport's queue, which needs a durable save before it sends.
final class KeychainResumeStore: MoshResumeStore, @unchecked Sendable {
    static let shared = KeychainResumeStore()

    let service: String

    init(service: String = "dev.ducktyping.clack.mosh-resume") {
        self.service = service
    }

    private func query(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            // Never match (or create) a synchronizable item: see the file header.
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    func load(sessionID: UUID) throws -> MoshResumeSecret? {
        var query = query(account: sessionID.uuidString)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw CredentialError.keychain(status) }
        return try JSONDecoder().decode(MoshResumeSecret.self, from: data)
    }

    func save(_ secret: MoshResumeSecret) throws {
        let data = try JSONEncoder().encode(secret)
        let match = query(account: secret.sessionID.uuidString)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(match as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw CredentialError.keychain(status) }
        var add = match
        add.merge(update) { $1 }
        add[kSecAttrLabel as String] = "Clack mosh session"
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw CredentialError.keychain(added) }
    }

    func delete(sessionID: UUID) throws {
        let status = SecItemDelete(query(account: sessionID.uuidString) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.keychain(status) }
    }

    func sessionIDs() throws -> [UUID] {
        var query = query()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        return (result as? [[String: Any]] ?? []).compactMap {
            ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:))
        }
    }

    /// The stored item's protection attributes (tests).
    func attributes(sessionID: UUID) throws -> [String: Any]? {
        var query = query(account: sessionID.uuidString)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        return result as? [String: Any]
    }
}

// MARK: - Snapshot files

/// One JSON file per suspended session in Application Support/Clack/Suspended, written
/// atomically with NSFileProtectionCompleteUntilFirstUserAuthentication; the directory and
/// each file are excluded from backups (a snapshot restored onto another phone, or after
/// the session moved on, is useless at best).
final class SuspendedSessionIndex: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()

    init(directory: URL = SuspendedSessionIndex.defaultDirectory) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Clack", isDirectory: true).appendingPathComponent("Suspended", isDirectory: true)
    }

    func url(for id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    func save(_ record: SuspendedSession) throws {
        let data = try JSONEncoder().encode(record)
        try lock.withLock {
            try prepareDirectory()
            var url = url(for: record.id)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }

    func load(id: UUID) -> SuspendedSession? {
        lock.withLock { Self.read(url(for: id)) }
    }

    /// Readable records newest first, and the ids of files that could not be read.
    func all() -> (records: [SuspendedSession], unreadable: [UUID]) {
        lock.withLock {
            var records: [SuspendedSession] = []
            var unreadable: [UUID] = []
            for url in files() {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
                // A file that can't be opened (data protection before the first unlock)
                // is left alone; one that opens but doesn't decode is of no use.
                guard let data = try? Data(contentsOf: url) else { continue }
                if let record = Self.decode(data), record.id == id {
                    records.append(record)
                } else {
                    unreadable.append(id)
                }
            }
            // All the sessions parked on quit share one timestamp. Keep their
            // cards in tab order regardless of which write finished first.
            records.sort { a, b in
                if a.suspendedAt != b.suspendedAt { return a.suspendedAt > b.suspendedAt }
                let x = a.order ?? .max, y = b.order ?? .max
                return x == y ? a.id.uuidString < b.id.uuidString : x < y
            }
            return (records, unreadable)
        }
    }

    func ids() -> [UUID] {
        lock.withLock { files().compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) } }
    }

    func delete(id: UUID) {
        lock.withLock { _ = try? FileManager.default.removeItem(at: url(for: id)) }
    }

    private func files() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return names.filter { $0.pathExtension == "json" }
    }

    private func prepareDirectory() throws {
        var dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
    }

    private static func read(_ url: URL) -> SuspendedSession? {
        (try? Data(contentsOf: url)).flatMap(decode)
    }

    private static func decode(_ data: Data) -> SuspendedSession? {
        guard let record = try? JSONDecoder().decode(SuspendedSession.self, from: data),
              record.version == SuspendedSession.currentVersion else { return nil }
        return record
    }
}
