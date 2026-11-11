import Foundation
import Security
import ClackTransport

/// A private key the user imported or made here, as listed in the UI (no secret material).
struct StoredKeyInfo: Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var kind: StoredKeyKind = .openSSH
}

enum CredentialError: LocalizedError, Equatable {
    case keychain(OSStatus)
    case missingKey
    case notOpenSSHKey
    case promptCancelled
    /// A device-bound (Secure Enclave) key couldn't be made or used.
    case deviceKey(String)

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "Keychain: \(message)"
        case .missingKey:
            return "The private key this host uses isn't in the Keychain on this device. If it was imported on another device, turn on Sync keys and passwords in Settings on both; otherwise edit the host to pick another. (A Secure Enclave key can't be brought over: it exists only on the device that made it.)"
        case .notOpenSSHKey:
            return "That isn't an OpenSSH private key (it should start with -----BEGIN OPENSSH PRIVATE KEY-----)."
        case .promptCancelled:
            return "Not connected: no password or passphrase entered."
        case .deviceKey(let message):
            return message
        }
    }
}

/// Passwords (one per host) and named private keys, in the Keychain. Every call
/// runs on a private serial queue, never the main thread: SecItem calls can block.
///
/// Items are generic passwords available when unlocked. By default they are
/// this-device-only, so they never sync through iCloud Keychain or land in an
/// unencrypted backup. With "Sync keys and passwords" on (`synchronizes`), this
/// store's two services are synchronizable instead (CredentialSync.swift does the
/// switch-over). No other Keychain item of the app is ever made synchronizable.
final class CredentialStore: CredentialSource, @unchecked Sendable {
    static let shared = CredentialStore()

    /// Bool in UserDefaults, default off: this device's passwords and keys sync through
    /// iCloud Keychain. Device-local (it is not itself synced).
    static let synchronizesKey = "syncKeychain"

    let passwordService: String
    let keyService: String
    /// Device-bound (Secure Enclave) keys: always this-device-only, never synced (DeviceKeys.swift).
    let deviceKeyService: String
    let queue = DispatchQueue(label: "dev.ducktyping.clack.keychain")
    /// Where the sync choice is saved (nil: not saved, for tests).
    let preferences: UserDefaults?
    private let modeLock = NSLock()
    private var syncMode: Bool

    init(servicePrefix: String = "dev.ducktyping.clack", preferences: UserDefaults? = .standard) {
        passwordService = servicePrefix + ".password"
        keyService = servicePrefix + ".privatekey"
        deviceKeyService = servicePrefix + ".devicekey"
        self.preferences = preferences
        syncMode = preferences?.bool(forKey: Self.synchronizesKey) ?? false
    }

    /// True while items are written as synchronizable (and found in both forms).
    var synchronizes: Bool {
        get { modeLock.withLock { syncMode } }
        set {
            modeLock.withLock { syncMode = newValue }
            preferences?.set(newValue, forKey: Self.synchronizesKey)
        }
    }

    var scope: KeychainScope { synchronizes ? .synced : .local }

    // MARK: Passwords (account = host id)

    func password(hostID: UUID) async throws -> String? {
        try await run {
            try Self.read(service: self.passwordService, account: hostID.uuidString, scope: self.scope)
                .map { String(decoding: $0, as: UTF8.self) }
        }
    }

    func setPassword(_ password: String, hostID: UUID) async throws {
        try await run {
            try Self.upsert(service: self.passwordService, account: hostID.uuidString,
                            label: nil, data: Data(password.utf8), scope: self.scope)
        }
    }

    func deletePassword(hostID: UUID) async throws {
        try await run { try Self.delete(service: self.passwordService, account: hostID.uuidString, scope: self.scope) }
    }

    // MARK: Private keys (account = key id, label = display name)

    private struct KeyPayload: Codable {
        var openSSH: String
        var passphrase: String?
    }

    /// Stores a pasted OpenSSH private key under a new id and returns it.
    func importKey(name: String, openSSH: String, passphrase: String?) async throws -> StoredKeyInfo {
        let text = openSSH.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.looksLikeOpenSSHKey(text) else { throw CredentialError.notOpenSSHKey }
        let info = StoredKeyInfo(id: UUID(), name: name)
        let payload = KeyPayload(openSSH: text + "\n", passphrase: passphrase?.isEmpty == false ? passphrase : nil)
        let data = try JSONEncoder().encode(payload)
        try await run {
            try Self.upsert(service: self.keyService, account: info.id.uuidString, label: name, data: data,
                            scope: self.scope)
        }
        return info
    }

    func listKeys() async throws -> [StoredKeyInfo] {
        try await run {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: self.keyService,
                // Synced: Any, so a key with both copies mid-switch is found (and listed once).
                kSecAttrSynchronizable as String: self.scope.queryValue,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.keychain(status) }
            let items = result as? [[String: Any]] ?? []
            var seen = Set<UUID>()
            let openSSH = items.compactMap { attrs -> StoredKeyInfo? in
                guard let account = attrs[kSecAttrAccount as String] as? String,
                      let id = UUID(uuidString: account), seen.insert(id).inserted else { return nil }
                return StoredKeyInfo(id: id, name: attrs[kSecAttrLabel as String] as? String ?? "key")
            }
            let deviceBound = try self.listDeviceKeys()
            return (openSSH + deviceBound)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    func deleteKey(id: UUID) async throws {
        try await run {
            try Self.delete(service: self.keyService, account: id.uuidString, scope: self.scope)
            try self.deleteDeviceKey(account: id.uuidString)
        }
    }

    /// A stored key's text, passphrase (if saved) and display name.
    func keyMaterial(id: UUID) async throws -> StoredKeyMaterial? {
        try await run {
            guard let (data, label) = try Self.readWithLabel(service: self.keyService, account: id.uuidString,
                                                             scope: self.scope),
                  let payload = try? JSONDecoder().decode(KeyPayload.self, from: data) else { return nil }
            return StoredKeyMaterial(name: label ?? "key", openSSH: payload.openSSH, passphrase: payload.passphrase)
        }
    }

    /// Saves (replaces) the passphrase stored with a key.
    func setPassphrase(_ passphrase: String, keyID: UUID) async throws {
        try await run {
            guard let (data, label) = try Self.readWithLabel(service: self.keyService, account: keyID.uuidString,
                                                             scope: self.scope),
                  var payload = try? JSONDecoder().decode(KeyPayload.self, from: data) else {
                throw CredentialError.missingKey
            }
            payload.passphrase = passphrase.isEmpty ? nil : passphrase
            try Self.upsert(service: self.keyService, account: keyID.uuidString, label: label,
                            data: try JSONEncoder().encode(payload), scope: self.scope)
        }
    }

    static func looksLikeOpenSSHKey(_ text: String) -> Bool {
        text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----")
            && text.contains("-----END OPENSSH PRIVATE KEY-----")
    }

    // MARK: SecItem plumbing (called on `queue` only)

    func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private static func read(service: String, account: String, scope: KeychainScope) throws -> Data? {
        try readWithLabel(service: service, account: account, scope: scope)?.0
    }

    /// Synced: the synchronizable copy if there is one, else a this-device copy left
    /// from before the switch. Local: this-device items only.
    private static func readWithLabel(service: String, account: String, scope: KeychainScope) throws -> (Data, String?)? {
        for synchronizable in scope.readOrder {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: synchronizable,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnData as String: true,
                kSecReturnAttributes as String: true,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess else { throw CredentialError.keychain(status) }
            guard let attrs = result as? [String: Any], let data = attrs[kSecValueData as String] as? Data else { continue }
            return (data, attrs[kSecAttrLabel as String] as? String)
        }
        return nil
    }

    /// Writes the item in the scope's form. Synced: a this-device copy left from before
    /// the switch is removed once the synchronizable one is written.
    static func upsert(service: String, account: String, label: String?, data: Data, scope: KeychainScope) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: scope.writesSynchronizable,
        ]
        var update: [String: Any] = [kSecValueData as String: data]
        if let label { update[kSecAttrLabel as String] = label }
        let status = SecItemUpdate(match as CFDictionary, update as CFDictionary)
        if status != errSecSuccess {
            guard status == errSecItemNotFound else { throw CredentialError.keychain(status) }
            var add = match
            add.merge(update) { $1 }
            add[kSecAttrAccessible as String] = scope.accessibility
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw CredentialError.keychain(addStatus) }
        }
        if scope == .synced {
            try delete(service: service, account: account, synchronizable: kCFBooleanFalse as Any)
        }
    }

    /// Synced: deletes every copy, which removes it on every device. Local: this
    /// device's copy only (a synchronizable copy, if any, stays in iCloud Keychain).
    private static func delete(service: String, account: String, scope: KeychainScope) throws {
        try delete(service: service, account: account, synchronizable: scope.queryValue)
    }

    static func delete(service: String, account: String, synchronizable: Any) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.keychain(status) }
    }
}
