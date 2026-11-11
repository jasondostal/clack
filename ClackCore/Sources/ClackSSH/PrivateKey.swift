import Crypto
import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// Turns private key text into a key NIOSSH can sign with.
///
/// OpenSSH format, unencrypted or passphrase-protected (bcrypt KDF with aes128/192/256-ctr,
/// aes128/192/256-cbc or aes128/256-gcm@openssh.com; `ssh-keygen` uses aes256-ctr):
/// - ssh-ed25519
/// - ecdsa-sha2-nistp256 / nistp384 / nistp521
/// - ssh-rsa, 2048 bits or more (signs with rsa-sha2-512/256 via the vendored swift-nio-ssh)
///
/// RSA keys also in PEM form ("BEGIN RSA PRIVATE KEY", optionally encrypted with
/// AES-128/192/256-CBC or DES-EDE3-CBC the old OpenSSL way) and unencrypted PKCS#8
/// ("BEGIN PRIVATE KEY"); see RSAKeys.swift.
///
/// Not supported (each fails with a specific `authFailed` message): chacha20-poly1305
/// encrypted files, FIDO `sk-*` keys, DSA, RSA under 2048 bits, encrypted PKCS#8, and PEM
/// files of other key types.
enum PrivateKeyParser {
    struct Failure: Error, Equatable, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// More bcrypt rounds than this is not a real key: refuse rather than spin for minutes.
    static let maximumBcryptRounds: UInt32 = 4096

    static func parse(openSSH text: String, passphrase: String?) throws -> NIOSSHPrivateKey {
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if let pem = try PEMPrivateKey(text: text) {
            return try pem.rsaComponents(passphrase: passphrase).privateKey()
        }
        let container = try Container(text: text)

        switch container.keyType {
        case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            break
        case "ssh-rsa":
            // Refused before asking for a passphrase: the size is in the clear.
            try RSAKeyComponents.checkSize(RSAKeyComponents.bits(publicKeyBlob: container.publicBlob) ?? 0)
        default:
            throw Failure(message: "Unsupported private key type \(container.keyType).")
        }

        var section = try container.decryptedPrivateSection(passphrase: passphrase)
        guard
            let check0 = section.readInteger(as: UInt32.self),
            let check1 = section.readInteger(as: UInt32.self)
        else { throw Failure(message: "Private key is corrupt (truncated private section).") }
        guard check0 == check1 else {
            throw Failure(message: container.isEncrypted
                ? "Could not decrypt the private key: wrong passphrase?"
                : "Private key is corrupt (check bytes mismatch).")
        }
        guard let keyType = section.readSSHStringValue(), keyType == container.keyType else {
            throw Failure(message: "Private key is corrupt (key type mismatch).")
        }

        let key: NIOSSHPrivateKey
        if keyType == "ssh-ed25519" {
            key = try parseEd25519(&section)
        } else if keyType == "ssh-rsa" {
            key = try RSAKeyComponents.readOpenSSH(&section).privateKey()
        } else {
            key = try parseECDSA(&section, keyType: keyType)
        }
        // The private half must belong to the public key stored in the clear.
        guard Data(publicKeyBlob(key)) == container.publicBlob else {
            throw Failure(message: "Private key is corrupt (public key mismatch).")
        }
        return key
    }

    /// The SSH wire-format blob of a public key ("string type, ...").
    static func publicKeyBlob(_ key: NIOSSHPrivateKey) -> [UInt8] {
        publicKeyBlob(key.publicKey)
    }

    static func publicKeyBlob(_ key: NIOSSHPublicKey) -> [UInt8] {
        // "type base64" is the only public serialisation swift-nio-ssh offers.
        let line = String(openSSHPublicKey: key)
        let base64 = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        return [UInt8](Data(base64Encoded: base64) ?? Data())
    }

    // MARK: Ed25519

    private static func parseEd25519(_ section: inout ByteBuffer) throws -> NIOSSHPrivateKey {
        // string pk (32), string sk (64: seed || pk), string comment
        guard
            let publicKey = section.readSSHBytes(), publicKey.count == 32,
            let secret = section.readSSHBytes(), secret.count == 64
        else { throw Failure(message: "Private key is corrupt (bad ed25519 layout).") }
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32))
            guard key.publicKey.rawRepresentation == publicKey, secret.suffix(32) == publicKey else {
                throw Failure(message: "Private key is corrupt (public key mismatch).")
            }
            return NIOSSHPrivateKey(ed25519Key: key)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: "Could not read the ed25519 private key (\(error)).")
        }
    }

    // MARK: ECDSA

    private static func parseECDSA(_ section: inout ByteBuffer, keyType: String) throws -> NIOSSHPrivateKey {
        guard
            let curve = section.readSSHStringValue(),
            let q = section.readSSHBytes(),
            let d = section.readSSHBytes()
        else { throw Failure(message: "Private key is corrupt (bad ECDSA layout).") }

        func scalar(_ length: Int) throws -> Data {
            // mpint: big-endian, may carry a leading 0x00 or be shorter than the field.
            var bytes = d.drop(while: { $0 == 0 })
            guard bytes.count <= length else { throw Failure(message: "Private key is corrupt (ECDSA scalar too long).") }
            bytes = Data(repeating: 0, count: length - bytes.count) + bytes
            return Data(bytes)
        }

        do {
            switch (keyType, curve) {
            case ("ecdsa-sha2-nistp256", "nistp256"):
                let key = try P256.Signing.PrivateKey(rawRepresentation: scalar(32))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p256Key: key)
            case ("ecdsa-sha2-nistp384", "nistp384"):
                let key = try P384.Signing.PrivateKey(rawRepresentation: scalar(48))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p384Key: key)
            case ("ecdsa-sha2-nistp521", "nistp521"):
                let key = try P521.Signing.PrivateKey(rawRepresentation: scalar(66))
                guard key.publicKey.x963Representation == q else { throw Failure(message: "Private key is corrupt (public key mismatch).") }
                return NIOSSHPrivateKey(p521Key: key)
            default:
                throw Failure(message: "Unsupported ECDSA curve \(curve) for \(keyType).")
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
        var kdfSalt: [UInt8]?
        var bcryptRounds: UInt32?
        var keyType: String
        var publicBlob: Data
        /// Still encrypted when `isEncrypted`.
        var privateSection: ByteBuffer
        /// Whatever follows the private section: the AEAD tag for GCM-encrypted files.
        var trailer: [UInt8]

        var isEncrypted: Bool { cipher != "none" }

        init(text: String) throws {
            let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
            let end = "-----END OPENSSH PRIVATE KEY-----"
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(begin), trimmed.hasSuffix(end) else {
                if trimmed.hasPrefix("-----BEGIN") {
                    throw Failure(message: "Not an OpenSSH-format private key (this looks like a PEM key: only RSA keys can be read in PEM form). Convert it with `ssh-keygen -p -f <key>`.")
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
            guard let publicBlob = buffer.readSSHBytes() else {
                throw Failure(message: "Private key is corrupt (missing public key).")
            }
            var blob = ByteBuffer(bytes: publicBlob)
            guard let keyType = blob.readSSHStringValue() else {
                throw Failure(message: "Private key is corrupt (missing public key type).")
            }
            guard let privateSection = buffer.readSSHBuffer() else {
                throw Failure(message: "Private key is corrupt (missing private section).")
            }
            self.cipher = cipher
            self.kdf = kdf
            self.keyType = keyType
            self.publicBlob = publicBlob
            self.privateSection = privateSection
            self.trailer = buffer.readBytes(length: buffer.readableBytes) ?? []
            if kdf == "bcrypt" {
                self.kdfSalt = kdfOptions.readSSHBytes().map { [UInt8]($0) }
                self.bcryptRounds = kdfOptions.readInteger(as: UInt32.self)
            } else {
                self.kdfSalt = nil
                self.bcryptRounds = nil
            }
        }

        /// The private section in the clear (still starting with the two check words).
        func decryptedPrivateSection(passphrase: String?) throws -> ByteBuffer {
            guard isEncrypted else {
                guard kdf == "none" else { throw Failure(message: "Private key is corrupt (key derivation \(kdf) without a cipher).") }
                return privateSection
            }
            guard let algorithm = OpenSSHKeyCipher(name: cipher) else {
                throw Failure(message: "Private key is encrypted with \(cipher), which is not supported (\(OpenSSHKeyCipher.supportedNames.joined(separator: ", ")) are).")
            }
            guard kdf == "bcrypt" else {
                throw Failure(message: "Private key uses the \(kdf) key derivation function, which is not supported.")
            }
            guard let salt = kdfSalt, !salt.isEmpty, let rounds = bcryptRounds, rounds >= 1 else {
                throw Failure(message: "Private key is corrupt (bad bcrypt parameters).")
            }
            guard rounds <= PrivateKeyParser.maximumBcryptRounds else {
                throw Failure(message: "Private key was encrypted with \(rounds) bcrypt rounds; at most \(PrivateKeyParser.maximumBcryptRounds) are supported. Re-encrypt it with `ssh-keygen -p -a 16 -f <key>`.")
            }
            guard let passphrase else {
                throw Failure(message: "Private key is encrypted; a passphrase is required.")
            }
            let ciphertext = [UInt8](privateSection.readableBytesView)
            guard !ciphertext.isEmpty, ciphertext.count % algorithm.blockSize == 0, trailer.count >= algorithm.tagLength else {
                throw Failure(message: "Private key is corrupt (encrypted section has a bad length).")
            }
            guard let keyAndIV = BcryptPBKDF.derive(
                password: Array(passphrase.utf8), salt: salt, rounds: Int(rounds),
                keyLength: algorithm.keyLength + algorithm.ivLength
            ) else {
                throw Failure(message: "Private key is corrupt (bad bcrypt parameters).")
            }
            do {
                let plaintext = try algorithm.decrypt(ciphertext, tag: Array(trailer.prefix(algorithm.tagLength)), keyAndIV: keyAndIV)
                return ByteBuffer(bytes: plaintext)
            } catch is OpenSSHKeyCipher.AuthenticationFailed {
                throw Failure(message: "Could not decrypt the private key: wrong passphrase?")
            }
        }
    }
}

extension ByteBuffer {
    mutating func readSSHBuffer() -> ByteBuffer? {
        let save = self
        guard let length = readInteger(as: UInt32.self), let slice = readSlice(length: Int(length)) else {
            self = save
            return nil
        }
        return slice
    }

    mutating func readSSHBytes() -> Data? {
        readSSHBuffer().map { Data($0.readableBytesView) }
    }

    mutating func readSSHStringValue() -> String? {
        readSSHBuffer().flatMap { String(bytes: $0.readableBytesView, encoding: .utf8) }
    }
}
