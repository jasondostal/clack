import Foundation
import ClackSSH
import ClackTransport

/// A device-bound (Secure Enclave) key as the agent needs it before any signature: name,
/// public key, whether it asks each time. Read without loading the key (no prompt).
struct DeviceKeyInfo: Sendable, Equatable {
    var name: String
    var publicKeyLine: String
    var requiresUserPresence: Bool
}

/// Turns a host's offered key ids into the keys its forwarded agent lists.
///
/// - An imported or generated key (OpenSSH text): listed from its clear header; the key
///   itself is read at the first signature and kept in memory for the connection. An
///   encrypted key needs its passphrase saved (or, for the key the host signs in with,
///   typed for this session); without one it isn't offered.
/// - A Secure Enclave key: loaded for every signature through the credential source,
///   which asks for Face ID first when the key was made with "Ask each time". The key
///   object user auth signed in with is never reused for this (its Face ID was for the
///   sign-in), so each forwarded signature gets its own.
/// - A key that is gone (deleted, or on another device) is skipped.
enum AgentKeys {
    static func offered(for host: HostProfile, signInCredential: Credential?,
                        credentials: any CredentialSource) async -> [AgentOfferedKey] {
        let signInKey: UUID?
        if case .key(let id) = host.auth { signInKey = id } else { signInKey = nil }
        var keys: [AgentOfferedKey] = []
        for id in host.agentForwarding.offeredKeyIDs(signInKey: signInKey) {
            let typed: String?
            if id == signInKey, case .privateKey(_, let passphrase)? = signInCredential { typed = passphrase } else { typed = nil }
            if let key = await offered(id: id, hostName: host.displayName, typedPassphrase: typed, credentials: credentials) {
                keys.append(key)
            }
        }
        return keys
    }

    static func offered(id: UUID, hostName: String, typedPassphrase: String?,
                        credentials: any CredentialSource) async -> AgentOfferedKey? {
        if let material = try? await credentials.keyMaterial(id: id) {
            guard let line = try? SSHKeyFormat.publicKeyLine(openSSH: material.openSSH, fallbackComment: material.name),
                  let blob = blob(ofPublicKeyLine: line) else { return nil }
            let passphrase = typedPassphrase ?? material.passphrase
            if OpenSSHKeyInfo.isEncrypted(material.openSSH) && (passphrase ?? "").isEmpty { return nil }
            let text = material.openSSH
            let cache = LoadedKey()
            let identity = SSHAgentIdentity(publicKeyBlob: blob, comment: material.name, id: id.uuidString) {
                try cache.get { try SSHSigningKey(openSSH: text, passphrase: passphrase) }
            }
            return AgentOfferedKey(keyID: id, name: material.name, asksEachTime: false, identity: identity)
        }
        if let device = try? await credentials.deviceKeyInfo(id: id), let blob = blob(ofPublicKeyLine: device.publicKeyLine) {
            let reason = "\(hostName) wants to sign with \(device.name)"
            let identity = SSHAgentIdentity(publicKeyBlob: blob, comment: device.name, id: id.uuidString) {
                guard let key = try await credentials.deviceSigningKey(id: id, reason: reason) as? SSHSigningKey else {
                    throw CredentialError.missingKey
                }
                return key
            }
            return AgentOfferedKey(keyID: id, name: device.name, asksEachTime: device.requiresUserPresence, identity: identity)
        }
        return nil
    }

    /// The wire-format blob of "type base64 [comment]".
    static func blob(ofPublicKeyLine line: String) -> Data? {
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        return Data(base64Encoded: String(fields[1]))
    }

    /// A software key read once, then kept for the connection (in memory only).
    private final class LoadedKey: @unchecked Sendable {
        private let lock = NSLock()
        private var key: SSHSigningKey?

        func get(_ load: () throws -> SSHSigningKey) throws -> SSHSigningKey {
            try lock.withLock {
                if let key { return key }
                let loaded = try load()
                key = loaded
                return loaded
            }
        }
    }
}

extension CredentialStore {
    /// A Secure Enclave key's name, public key line and "Ask each time", without loading it.
    func deviceKeyInfo(id: UUID) async throws -> DeviceKeyInfo? {
        guard let stored = try await deviceKey(id: id) else { return nil }
        let name = try await run { try self.listDeviceKeys().first { $0.id == id }?.name } ?? "key"
        return DeviceKeyInfo(name: name, publicKeyLine: stored.publicKeyLine, requiresUserPresence: stored.requiresUserPresence)
    }
}
