import CryptoKit
import Foundation
import LocalAuthentication
import Security
import ClackSSH
import ClackTransport

// Keys made on this device: Ed25519 (software, stored like an imported key) and
// Secure Enclave P-256 keys (device-bound, never synced).

/// What kind of private key a stored key is.
enum StoredKeyKind: Equatable, Sendable {
    /// OpenSSH key text in the Keychain: imported, or an Ed25519 key generated here.
    /// Follows Sync keys and passwords like every other credential.
    case openSSH
    /// A P-256 key in this device's Secure Enclave. Only an opaque wrapped blob is
    /// stored (this device only); the private key can't be read out, copied or synced.
    case secureEnclave(requiresUserPresence: Bool)
    /// Debug builds only: a software P-256 key standing in for the Secure Enclave
    /// (Simulator, tests). Stored and treated exactly like an enclave key.
    case enclaveStandIn(requiresUserPresence: Bool)

    /// Lives on this device only and can never be synced or recovered.
    var isDeviceBound: Bool { self != .openSSH }

    var requiresUserPresence: Bool {
        switch self {
        case .openSSH: return false
        case .secureEnclave(let presence), .enclaveStandIn(let presence): return presence
        }
    }

    /// The marker the key list and pickers show; nil for an ordinary key.
    var badge: String? {
        switch self {
        case .openSSH: return nil
        case .secureEnclave: return "Secure Enclave \u{00B7} this device only"
        case .enclaveStandIn: return "Simulated enclave (debug) \u{00B7} this device only"
        }
    }
}

// MARK: Backends

/// Which implementation made a device-bound key (saved with it).
enum DeviceKeyBackendID: String, Codable, Sendable {
    case secureEnclave
    /// Never produced or accepted by a release build.
    case debugStandIn
}

/// Makes and loads device-bound P-256 keys. The real one is the Secure Enclave; debug
/// builds also have a software stand-in so the whole flow runs in the Simulator and
/// in tests, where the enclave isn't reliably there.
protocol DeviceKeyBackend: Sendable {
    var id: DeviceKeyBackendID { get }
    /// A new key, as the opaque blob to keep. `requiresUserPresence`: every use asks
    /// for Face ID / Touch ID / the passcode.
    func generate(requiresUserPresence: Bool) throws -> Data
    /// The key behind `blob`, ready to sign. `context`: an `LAContext` already
    /// evaluated for this use, so signing doesn't prompt again (nil: none needed).
    func signingKey(blob: Data, context: LAContext?) throws -> SSHSigningKey
}

/// CryptoKit's Secure Enclave. The blob (`dataRepresentation`) is the key wrapped by
/// this device's enclave: useless anywhere else, so it is never synced.
struct SecureEnclaveBackend: DeviceKeyBackend {
    var id: DeviceKeyBackendID { .secureEnclave }

    static var isAvailable: Bool { SecureEnclave.isAvailable }

    func generate(requiresUserPresence: Bool) throws -> Data {
        var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
        if requiresUserPresence { flags.insert(.userPresence) }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           flags, &error) else {
            throw error.map { $0.takeRetainedValue() as Error } ?? CredentialError.deviceKey("Couldn't set up the key's access control.")
        }
        return try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation
    }

    func signingKey(blob: Data, context: LAContext?) throws -> SSHSigningKey {
        SSHSigningKey(secureEnclaveP256: try SecureEnclave.P256.Signing.PrivateKey(
            dataRepresentation: blob, authenticationContext: context))
    }
}

#if DEBUG
/// DEBUG ONLY. A software P-256 key in place of the Secure Enclave, for the Simulator
/// and tests. Its blob is the raw private key (kept this-device-only like the real
/// one), so it is nothing like enclave-grade protection, and it is labelled as
/// simulated everywhere it shows. Release builds don't contain it.
struct SoftwareEnclaveStandIn: DeviceKeyBackend {
    var id: DeviceKeyBackendID { .debugStandIn }

    func generate(requiresUserPresence: Bool) throws -> Data {
        P256.Signing.PrivateKey().rawRepresentation
    }

    func signingKey(blob: Data, context: LAContext?) throws -> SSHSigningKey {
        SSHSigningKey(p256: try P256.Signing.PrivateKey(rawRepresentation: blob))
    }
}
#endif

enum DeviceKeyBackends {
    /// The backend that made a stored key; nil when this build can't use it (a
    /// stand-in key in a release build).
    static func backend(_ id: DeviceKeyBackendID) -> (any DeviceKeyBackend)? {
        switch id {
        case .secureEnclave: return SecureEnclaveBackend()
        case .debugStandIn:
            #if DEBUG
            return SoftwareEnclaveStandIn()
            #else
            return nil
            #endif
        }
    }

    /// What "Secure Enclave key" generates with: the enclave when this device has
    /// one; in a debug build without one (the Simulator), the labelled stand-in;
    /// otherwise nothing, and the option isn't offered.
    static var forGenerating: (any DeviceKeyBackend)? {
        if SecureEnclaveBackend.isAvailable { return SecureEnclaveBackend() }
        #if DEBUG
        return SoftwareEnclaveStandIn()
        #else
        return nil
        #endif
    }
}

// MARK: Store

/// A device-bound key as stored (no secret: the blob only works inside this device's
/// enclave; for the debug stand-in it is the raw key).
struct StoredDeviceKey: Codable, Equatable, Sendable {
    var backend: DeviceKeyBackendID
    var blob: Data
    /// "ecdsa-sha2-nistp256 AAAA… name", made once at creation.
    var publicKeyLine: String
    var requiresUserPresence: Bool

    var kind: StoredKeyKind {
        backend == .secureEnclave ? .secureEnclave(requiresUserPresence: requiresUserPresence)
                                  : .enclaveStandIn(requiresUserPresence: requiresUserPresence)
    }
}

/// Device-bound keys live under their own Keychain service, `<prefix>.devicekey`,
/// always this-device-only (`WhenUnlockedThisDeviceOnly`, never synchronizable).
/// Keychain sync (CredentialSync.swift) names only the password and private-key
/// services, so these are never offered to iCloud Keychain whatever the switch says.
extension CredentialStore {
    /// A new Ed25519 key, stored exactly like an imported one (OpenSSH text, no
    /// passphrase: the Keychain protects it). Follows Sync keys and passwords.
    func generateEd25519Key(name: String) async throws -> (info: StoredKeyInfo, publicKeyLine: String) {
        let generated = SSHKeyFormat.generateEd25519(comment: name)
        let info = try await importKey(name: name, openSSH: generated.privateKeyOpenSSH, passphrase: nil)
        return (info, generated.publicKeyLine)
    }

    /// A new device-bound P-256 key from `backend` (the Secure Enclave in the app).
    func generateDeviceKey(name: String, requiresUserPresence: Bool,
                           backend: any DeviceKeyBackend) async throws -> (info: StoredKeyInfo, publicKeyLine: String) {
        try await run {
            let blob = try backend.generate(requiresUserPresence: requiresUserPresence)
            // Loading the key and reading its public half never prompts.
            let line = try backend.signingKey(blob: blob, context: nil).publicKeyLine(comment: name)
            let stored = StoredDeviceKey(backend: backend.id, blob: blob, publicKeyLine: line,
                                         requiresUserPresence: requiresUserPresence)
            let info = StoredKeyInfo(id: UUID(), name: name, kind: stored.kind)
            try Self.upsert(service: self.deviceKeyService, account: info.id.uuidString, label: name,
                            data: try JSONEncoder().encode(stored), scope: .local)
            return (info, line)
        }
    }

    /// The stored device-bound key with this id, nil if there isn't one.
    func deviceKey(id: UUID) async throws -> StoredDeviceKey? {
        try await run { try self.readDeviceKey(account: id.uuidString)?.key }
    }

    /// The public key line of any stored key, for authorized_keys. Imported keys: from
    /// the key file's clear-text header (no passphrase needed).
    func publicKeyLine(id: UUID) async throws -> String? {
        if let device = try await deviceKey(id: id) { return device.publicKeyLine }
        guard let material = try await keyMaterial(id: id) else { return nil }
        return try SSHKeyFormat.publicKeyLine(openSSH: material.openSSH, fallbackComment: material.name)
    }

    /// The device-bound key `id` ready to sign, nil if `id` isn't one. A key made with
    /// "Ask each time" asks for Face ID / Touch ID / the passcode first, here and not
    /// while signing: the signature is made on the SSH event loop, which mustn't wait
    /// on a person.
    func deviceSigningKey(id: UUID, reason: String) async throws -> (any SigningKey)? {
        guard let stored = try await deviceKey(id: id) else { return nil }
        guard let backend = DeviceKeyBackends.backend(stored.backend) else {
            throw CredentialError.deviceKey("This key was made by a debug build of Clack and can't be used by this one. Make a new key.")
        }
        var context: LAContext?
        if stored.requiresUserPresence {
            let evaluated = LAContext()
            if stored.backend == .secureEnclave
                || evaluated.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
                try await Self.confirmPresence(evaluated, reason: reason)
                context = evaluated
            }
            // The stand-in on a Simulator with no passcode: nothing to ask with.
        }
        let ready = context
        return try await run { try backend.signingKey(blob: stored.blob, context: ready) }
    }

    private static func confirmPresence(_ context: LAContext, reason: String) async throws {
        do {
            _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback:
                throw CredentialError.promptCancelled
            case .passcodeNotSet:
                throw CredentialError.deviceKey("This key needs a device passcode, and none is set.")
            default:
                throw CredentialError.deviceKey(error.localizedDescription)
            }
        }
    }

    /// Every device-bound key (for the list), with its kind.
    func listDeviceKeys() throws -> [StoredKeyInfo] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deviceKeyService,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        let rows = (result as? [[String: Any]]) ?? (result as? [String: Any]).map { [$0] } ?? []
        return rows.compactMap { attrs in
            guard let account = attrs[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account),
                  let data = attrs[kSecValueData as String] as? Data,
                  let stored = try? JSONDecoder().decode(StoredDeviceKey.self, from: data) else { return nil }
            return StoredKeyInfo(id: id, name: attrs[kSecAttrLabel as String] as? String ?? "key", kind: stored.kind)
        }
    }

    private func readDeviceKey(account: String) throws -> (key: StoredDeviceKey, label: String?)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deviceKeyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        guard let attrs = result as? [String: Any], let data = attrs[kSecValueData as String] as? Data,
              let key = try? JSONDecoder().decode(StoredDeviceKey.self, from: data) else { return nil }
        return (key, attrs[kSecAttrLabel as String] as? String)
    }

    /// Deletes a device-bound key's blob: the key is gone for good (the enclave keeps
    /// nothing of its own).
    func deleteDeviceKey(account: String) throws {
        try Self.delete(service: deviceKeyService, account: account, synchronizable: kCFBooleanFalse as Any)
    }
}
