import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH
import SpliceTransport

/// Turns OpenSSH-format private key text into a key NIOSSH can sign with.
///
/// Supported:
/// - ssh-ed25519, unencrypted or passphrase-protected (bcrypt KDF, aes128-ctr / aes256-ctr,
///   which is what `ssh-keygen` produces by default).
/// - ecdsa-sha2-nistp256 / nistp384 / nistp521, unencrypted.
///
/// Not supported (each fails with a specific `authFailed` message):
/// - RSA: the SSH stack only produces legacy `ssh-rsa` (SHA-1) signatures, which OpenSSH
///   has refused by default since 8.8, so an RSA key would fail at the server anyway.
/// - passphrase-protected ECDSA keys, other ciphers (aes256-gcm, chacha20-poly1305),
///   bcrypt rounds >= 32 (`ssh-keygen -a 32+`), FIDO `sk-*` keys, PEM/PKCS#8 files.
enum PrivateKeyParser {
    struct Failure: Error, Equatable, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static func parse(openSSH text: String, passphrase: String?) throws -> NIOSSHPrivateKey {
        let container = try Container(text: text)
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }

        if container.isEncrypted {
            guard ["aes256-ctr", "aes128-ctr"].contains(container.cipher) else {
                throw Failure(message: "Private key is encrypted with \(container.cipher), which is not supported (aes256-ctr and aes128-ctr are).")
            }
            guard container.kdf == "bcrypt" else {
                throw Failure(message: "Private key uses the \(container.kdf) key derivation function, which is not supported.")
            }
            if let rounds = container.bcryptRounds, rounds >= 32 {
                throw Failure(message: "Private key was encrypted with \(rounds) bcrypt rounds; at most 31 are supported. Re-encrypt it with `ssh-keygen -p -a 16 -f <key>`.")
            }
            guard passphrase != nil else {
                throw Failure(message: "Private key is encrypted; a passphrase is required.")
            }
        }

        switch container.keyType {
        case "ssh-ed25519":
            do {
                let key = try Curve25519.Signing.PrivateKey(
                    sshEd25519: text, decryptionKey: passphrase.map { Data($0.utf8) }
                )
                return NIOSSHPrivateKey(ed25519Key: key)
            } catch {
                if container.isEncrypted {
                    throw Failure(message: "Could not decrypt the private key: wrong passphrase?")
                }
                throw Failure(message: "Could not read the ed25519 private key (\(error)).")
            }

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            if container.isEncrypted {
                throw Failure(message: "Passphrase-protected ECDSA keys are not supported yet. Use an ed25519 key, or remove the passphrase with `ssh-keygen -p -f <key>`.")
            }
            return try parseECDSA(container: container)

        case "ssh-rsa":
            throw Failure(message: "RSA keys are not supported: the SSH library can only make legacy ssh-rsa (SHA-1) signatures, which modern OpenSSH servers reject. Use an ed25519 key (`ssh-keygen -t ed25519`).")

        default:
            throw Failure(message: "Unsupported private key type \(container.keyType).")
        }
    }

    // MARK: ECDSA

    private static func parseECDSA(container: Container) throws -> NIOSSHPrivateKey {
        var buffer = container.privateSection
        guard
            let check0 = buffer.readInteger(as: UInt32.self),
            let check1 = buffer.readInteger(as: UInt32.self),
            check0 == check1
        else { throw Failure(message: "Private key is corrupt (check bytes mismatch).") }

        guard
            let keyType = buffer.readSSHStringValue(),
            keyType == container.keyType,
            let curve = buffer.readSSHStringValue(),
            let q = buffer.readSSHBytes(),
            let d = buffer.readSSHBytes()
        else { throw Failure(message: "Private key is corrupt (bad ECDSA layout).") }

        func scalar(_ length: Int) throws -> Data {
            // mpint: big-endian, may carry a leading 0x00 or be shorter than the field.
            var bytes = d.drop(while: { $0 == 0 })
            guard bytes.count <= length else { throw Failure(message: "Private key is corrupt (ECDSA scalar too long).") }
            bytes = Data(repeating: 0, count: length - bytes.count) + bytes
            return Data(bytes)
        }

        do {
            switch curve {
            case "nistp256":
                let key = try P256.Signing.PrivateKey(rawRepresentation: scalar(32))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p256Key: key)
            case "nistp384":
                let key = try P384.Signing.PrivateKey(rawRepresentation: scalar(48))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p384Key: key)
            case "nistp521":
                let key = try P521.Signing.PrivateKey(rawRepresentation: scalar(66))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p521Key: key)
            default:
                throw Failure(message: "Unsupported ECDSA curve \(curve).")
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: "Could not read the ECDSA private key (\(error)).")
        }
    }

    // MARK: Container

    /// The outer `openssh-key-v1` structure (see OpenSSH's PROTOCOL.key).
    struct Container {
        var cipher: String
        var kdf: String
        var bcryptRounds: UInt32?
        var keyType: String
        /// Still encrypted when `isEncrypted`.
        var privateSection: ByteBuffer

        var isEncrypted: Bool { cipher != "none" }

        init(text: String) throws {
            let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
            let end = "-----END OPENSSH PRIVATE KEY-----"
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(begin), trimmed.hasSuffix(end) else {
                if trimmed.hasPrefix("-----BEGIN") {
                    throw Failure(message: "Only OpenSSH-format private keys are supported (this looks like a PEM key). Convert it with `ssh-keygen -p -f <key>`.")
                }
                throw Failure(message: "Not an OpenSSH private key (missing BEGIN OPENSSH PRIVATE KEY).")
            }
            let body = trimmed.dropFirst(begin.count).dropLast(end.count)
                .filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: String(body)) else {
                throw Failure(message: "Private key is corrupt (bad base64).")
            }
            var buffer = ByteBuffer(bytes: data)
            let magic = Array("openssh-key-v1\0".utf8)
            guard buffer.readBytes(length: magic.count) == magic else {
                throw Failure(message: "Private key is corrupt (bad openssh-key-v1 header).")
            }
            guard
                let cipher = buffer.readSSHStringValue(),
                let kdf = buffer.readSSHStringValue(),
                var kdfOptions = buffer.readSSHBuffer(),
                let count = buffer.readInteger(as: UInt32.self)
            else { throw Failure(message: "Private key is corrupt (truncated header).") }
            guard count == 1 else {
                throw Failure(message: "Key files holding \(count) keys are not supported.")
            }
            guard var publicBlob = buffer.readSSHBuffer(), let keyType = publicBlob.readSSHStringValue() else {
                throw Failure(message: "Private key is corrupt (missing public key).")
            }
            guard let privateSection = buffer.readSSHBuffer() else {
                throw Failure(message: "Private key is corrupt (missing private section).")
            }
            self.cipher = cipher
            self.kdf = kdf
            self.keyType = keyType
            self.privateSection = privateSection
            if kdf == "bcrypt" {
                _ = kdfOptions.readSSHBuffer() // salt
                self.bcryptRounds = kdfOptions.readInteger(as: UInt32.self)
            } else {
                self.bcryptRounds = nil
            }
        }
    }
}

extension ByteBuffer {
    fileprivate mutating func readSSHBuffer() -> ByteBuffer? {
        let save = self
        guard let length = readInteger(as: UInt32.self), let slice = readSlice(length: Int(length)) else {
            self = save
            return nil
        }
        return slice
    }

    fileprivate mutating func readSSHBytes() -> Data? {
        readSSHBuffer().map { Data($0.readableBytesView) }
    }

    fileprivate mutating func readSSHStringValue() -> String? {
        readSSHBuffer().flatMap { String(bytes: $0.readableBytesView, encoding: .utf8) }
    }
}
