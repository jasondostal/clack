import Foundation
import NIOCore

extension SSHKeyFormat {
    /// What kind of key a private key file holds, read without its passphrase.
    public struct KeyDescription: Sendable, Equatable {
        /// The SSH key type, e.g. "ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa".
        public var algorithm: String
        /// Modulus size for RSA keys; nil for the others (their size is in the name).
        public var bits: Int?

        public init(algorithm: String, bits: Int? = nil) {
            self.algorithm = algorithm
            self.bits = bits
        }

        /// For people: "Ed25519", "ECDSA P-256", "RSA 3072".
        public var label: String {
            switch algorithm {
            case "ssh-ed25519": return "Ed25519"
            case "ecdsa-sha2-nistp256": return "ECDSA P-256"
            case "ecdsa-sha2-nistp384": return "ECDSA P-384"
            case "ecdsa-sha2-nistp521": return "ECDSA P-521"
            case "ssh-rsa": return bits.map { "RSA \($0)" } ?? "RSA"
            default: return algorithm
            }
        }
    }

    /// The key type (and RSA size) of an OpenSSH private key, from its clear-text header,
    /// or of an unencrypted PEM / PKCS#8 RSA key. nil if the text isn't one of those.
    public static func describe(privateKey text: String) -> KeyDescription? {
        if let container = try? PrivateKeyParser.Container(text: text) {
            let bits = container.keyType == "ssh-rsa" ? RSAKeyComponents.bits(publicKeyBlob: container.publicBlob) : nil
            return KeyDescription(algorithm: container.keyType, bits: bits)
        }
        if let pem = try? PEMPrivateKey(text: text), !pem.isEncrypted,
           let key = try? pem.rsaComponents(passphrase: nil) {
            return KeyDescription(algorithm: "ssh-rsa", bits: key.bits)
        }
        return nil
    }

    /// Whether `text` looks like a private key this library reads: OpenSSH, or an RSA
    /// key in PEM (PKCS#1) or PKCS#8 armour. A first look only; `prepareForImport` decides.
    public static func looksLikePrivateKey(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for label in ["OPENSSH PRIVATE KEY", "RSA PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY"] {
            if text.hasPrefix("-----BEGIN \(label)-----") && text.hasSuffix("-----END \(label)-----") { return true }
        }
        return false
    }

    /// Whether the key text needs a passphrase to be used (OpenSSH) or imported (PEM).
    public static func isEncrypted(privateKey text: String) -> Bool {
        if let container = try? PrivateKeyParser.Container(text: text) { return container.isEncrypted }
        if let pem = try? PEMPrivateKey(text: text) { return pem.isEncrypted }
        return false
    }

    /// Whether the text is a PEM / PKCS#8 key that `prepareForImport` turns into an OpenSSH key.
    public static func isPEM(privateKey text: String) -> Bool {
        (try? PEMPrivateKey(text: text)) != nil
    }

    /// A key ready to be stored.
    public struct ImportableKey: Sendable, Equatable {
        /// OpenSSH key text: the text as given for an OpenSSH key, else the converted key.
        public var openSSH: String
        /// The passphrase to keep with it; always nil for a converted key (it is stored
        /// unencrypted, like a key made on the device: the Keychain protects it).
        public var passphrase: String?
        public var description: KeyDescription
        /// The key arrived as PEM / PKCS#8 and was converted.
        public var converted: Bool
    }

    /// Checks pasted private key text and puts it in the form the app stores.
    ///
    /// - OpenSSH keys are kept as they are (an encrypted one stays encrypted; its
    ///   passphrase is kept only if given). RSA keys under 2048 bits are refused.
    /// - RSA keys in PEM or unencrypted PKCS#8 form become an unencrypted OpenSSH key
    ///   with `comment`. An encrypted PEM key needs `passphrase` now.
    public static func prepareForImport(_ text: String, passphrase: String?, comment: String) throws -> ImportableKey {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        do {
            if let pem = try PEMPrivateKey(text: text) {
                if pem.isEncrypted, passphrase == nil, pem.kind == .pkcs1RSA {
                    throw Failure(message: "This PEM key is encrypted: enter its passphrase to import it. Clack converts it to an OpenSSH key, kept in the Keychain.")
                }
                let key = try pem.rsaComponents(passphrase: passphrase)
                try RSAKeyComponents.checkSize(key.bits)
                _ = try key.privateKey()  // the numbers must make a working key
                return ImportableKey(openSSH: key.openSSHPrivateKey(comment: comment), passphrase: nil,
                                     description: KeyDescription(algorithm: "ssh-rsa", bits: key.bits), converted: true)
            }
            let container = try PrivateKeyParser.Container(text: text)
            var description = KeyDescription(algorithm: container.keyType)
            if container.keyType == "ssh-rsa" {
                guard let bits = RSAKeyComponents.bits(publicKeyBlob: container.publicBlob) else {
                    throw Failure(message: "Private key is corrupt (bad RSA public key).")
                }
                try RSAKeyComponents.checkSize(bits)
                description.bits = bits
            }
            return ImportableKey(openSSH: text + "\n", passphrase: passphrase, description: description, converted: false)
        } catch let failure as PrivateKeyParser.Failure {
            throw Failure(message: failure.message)
        }
    }
}
