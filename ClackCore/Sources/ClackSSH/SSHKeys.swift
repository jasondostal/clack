import Crypto
import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// A private key as a live key object, for `Credential.signingKey`. swift-nio-ssh signs
/// with it directly, so a Secure Enclave key never has to leave the enclave: the
/// enclave signs, this process only ever sees the signature.
///
/// - `init(secureEnclaveP256:)`: the real thing (Apple platforms). Signing may ask for
///   Face ID / passcode if the key was made with `.userPresence` and no already
///   evaluated `LAContext` was given when it was loaded; that prompt would block an
///   event loop thread, so callers should evaluate the context first (the app does).
/// - `init(p256:)` / `init(ed25519:)`: software keys, the same signature path. Tests and
///   the app's debug-only enclave stand-in use `init(p256:)`.
public struct SSHSigningKey: SigningKey {
    let key: NIOSSHPrivateKey
    public let algorithm: String
    /// The public key in SSH wire format ("string type, ...").
    public let publicKeyBlob: Data

    public init(p256 key: P256.Signing.PrivateKey) {
        self.init(NIOSSHPrivateKey(p256Key: key))
    }

    public init(ed25519 key: Curve25519.Signing.PrivateKey) {
        self.init(NIOSSHPrivateKey(ed25519Key: key))
    }

    #if canImport(Darwin)
    public init(secureEnclaveP256 key: SecureEnclave.P256.Signing.PrivateKey) {
        self.init(NIOSSHPrivateKey(secureEnclaveP256Key: key))
    }
    #endif

    init(_ key: NIOSSHPrivateKey) {
        self.key = key
        let line = String(openSSHPublicKey: key.publicKey)
        algorithm = line.split(separator: " ").first.map(String.init) ?? "unknown"
        publicKeyBlob = Data(PrivateKeyParser.publicKeyBlob(key))
    }

    /// "ecdsa-sha2-nistp256 AAAA… comment", for authorized_keys.
    public func publicKeyLine(comment: String?) -> String {
        SSHKeyFormat.publicKeyLine(algorithm: algorithm, blob: publicKeyBlob, comment: comment)
    }

    /// "SHA256:…", as `ssh-keygen -lf` prints it.
    public var fingerprint: String {
        HostKey(algorithm: algorithm, wireBlob: publicKeyBlob).fingerprint
    }
}

/// OpenSSH key text: public key lines, fingerprints, and writing a new Ed25519 key as
/// an `openssh-key-v1` file (unencrypted: the app keeps it in the Keychain, which is
/// what protects it; `ssh-keygen -N ''` writes the same layout).
public enum SSHKeyFormat {
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    /// A freshly generated key: the private key file and its public key line.
    public struct GeneratedKey: Sendable, Equatable {
        public var privateKeyOpenSSH: String
        public var publicKeyLine: String
    }

    /// A new random Ed25519 key.
    public static func generateEd25519(comment: String) -> GeneratedKey {
        let key = Curve25519.Signing.PrivateKey()
        return GeneratedKey(privateKeyOpenSSH: openSSHPrivateKey(ed25519: key, comment: comment),
                            publicKeyLine: SSHSigningKey(ed25519: key).publicKeyLine(comment: comment))
    }

    /// `key` as an unencrypted `openssh-key-v1` file (see OpenSSH's PROTOCOL.key).
    /// `checkInt`: the two matching words that open the private section (random in
    /// ssh-keygen; fixed only so tests can compare bytes).
    public static func openSSHPrivateKey(ed25519 key: Curve25519.Signing.PrivateKey, comment: String,
                                         checkInt: UInt32 = .random(in: .min ... .max)) -> String {
        let publicKey = key.publicKey.rawRepresentation
        let comment = sanitizedComment(comment) ?? ""
        var publicBlob = Data()
        publicBlob.appendSSHString(Data("ssh-ed25519".utf8))
        publicBlob.appendSSHString(publicKey)

        var section = Data()
        section.appendUInt32(checkInt)
        section.appendUInt32(checkInt)
        section.appendSSHString(Data("ssh-ed25519".utf8))
        section.appendSSHString(publicKey)
        section.appendSSHString(key.rawRepresentation + publicKey)  // seed || public, as OpenSSH stores it
        section.appendSSHString(Data(comment.utf8))
        return openSSHFile(publicBlob: publicBlob, privateSection: section)
    }

    /// An unencrypted openssh-key-v1 file around a public key blob and a private section
    /// (check words, key, comment; padding is added here).
    static func openSSHFile(publicBlob: Data, privateSection: Data) -> String {
        var section = privateSection
        var pad: UInt8 = 1
        while section.count % 8 != 0 {  // cipher "none" has an 8-byte block
            section.append(pad)
            pad += 1
        }

        var file = Data("openssh-key-v1".utf8) + [0]
        file.appendSSHString(Data("none".utf8))  // cipher
        file.appendSSHString(Data("none".utf8))  // kdf
        file.appendSSHString(Data())             // kdf options
        file.appendUInt32(1)                     // one key
        file.appendSSHString(publicBlob)
        file.appendSSHString(section)

        let base64 = file.base64EncodedString()
        var lines = ["-----BEGIN OPENSSH PRIVATE KEY-----"]
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        lines.append("-----END OPENSSH PRIVATE KEY-----")
        return lines.joined(separator: "\n") + "\n"
    }

    /// "type base64 comment". The comment is cleaned of line breaks and control
    /// characters (they would break an authorized_keys line); nil/empty: no comment.
    public static func publicKeyLine(algorithm: String, blob: Data, comment: String?) -> String {
        let head = algorithm + " " + blob.base64EncodedString()
        guard let comment = sanitizedComment(comment) else { return head }
        return head + " " + comment
    }

    /// The public key line of an OpenSSH private key, read from the file's clear-text
    /// header: no passphrase needed, nothing decrypted. Its comment is the one stored in
    /// the file when that can be read (unencrypted key), else `fallbackComment`.
    public static func publicKeyLine(openSSH text: String, fallbackComment: String?) throws -> String {
        let container: PrivateKeyParser.Container
        do { container = try PrivateKeyParser.Container(text: text) } catch let failure as PrivateKeyParser.Failure {
            throw Failure(message: failure.message)
        }
        let stored = container.isEncrypted ? nil : storedComment(container)
        return publicKeyLine(algorithm: container.keyType, blob: container.publicBlob,
                             comment: sanitizedComment(stored) ?? fallbackComment)
    }

    /// "SHA256:…" of a public key line, exactly as `ssh-keygen -lf` prints it.
    public static func fingerprint(publicKeyLine line: String) throws -> String {
        do { return try HostKey(openSSHPublicKey: line).fingerprint } catch let failure as PrivateKeyParser.Failure {
            throw Failure(message: failure.message)
        } catch {
            throw Failure(message: "Not an OpenSSH public key line (\(error)).")
        }
    }

    static func sanitizedComment(_ comment: String?) -> String? {
        guard let comment else { return nil }
        let cleaned = String(String.UnicodeScalarView(comment.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The comment inside an unencrypted key's private section (nil if it doesn't parse).
    private static func storedComment(_ container: PrivateKeyParser.Container) -> String? {
        var section = container.privateSection
        guard let check0 = section.readInteger(as: UInt32.self), let check1 = section.readInteger(as: UInt32.self),
              check0 == check1, let type = section.readSSHStringValue() else { return nil }
        // Fields before the comment: ed25519 pk, sk; ECDSA curve, Q, d; RSA n, e, d, iqmp, p, q.
        let fields = type == "ssh-ed25519" ? 2 : type.hasPrefix("ecdsa-sha2-") ? 3 : type == "ssh-rsa" ? 6 : 0
        guard fields > 0 else { return nil }
        for _ in 0..<fields where section.readSSHBuffer() == nil { return nil }
        return section.readSSHStringValue()
    }
}

extension Data {
    mutating func appendUInt32(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    mutating func appendSSHString(_ bytes: Data) {
        appendUInt32(UInt32(bytes.count))
        append(bytes)
    }
}
