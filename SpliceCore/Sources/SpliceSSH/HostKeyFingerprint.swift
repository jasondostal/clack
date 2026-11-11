import Crypto
import Foundation
import NIOCore
import NIOSSH
import SpliceTransport

extension HostKey {
    /// The algorithm name and `SHA256:` fingerprint of a server key, formatted exactly like
    /// `ssh-keygen -lf`: SHA-256 over the key's wire-format blob, base64 without padding.
    init(_ key: NIOSSHPublicKey) {
        var blob = ByteBuffer()
        key.write(to: &blob)
        self.init(algorithm: HostKey.algorithmName(of: key), wireBlob: Data(blob.readableBytesView))
    }

    init(algorithm: String, wireBlob: Data) {
        let digest = Data(SHA256.hash(data: wireBlob)).base64EncodedString()
        let unpadded = digest.replacingOccurrences(of: "=", with: "")
        self.init(algorithm: algorithm, fingerprint: "SHA256:" + unpadded)
    }

    private static func algorithmName(of key: NIOSSHPublicKey) -> String {
        // "ssh-ed25519 AAAA..." — the first field is the key's algorithm name.
        String(openSSHPublicKey: key).split(separator: " ").first.map(String.init) ?? "unknown"
    }
}

extension HostKey {
    /// Fingerprint of an OpenSSH public key line ("ssh-ed25519 AAAA... comment").
    init(openSSHPublicKey line: String) throws {
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { throw PrivateKeyParser.Failure(message: "Not an OpenSSH public key line.") }
        try self.init(NIOSSHPublicKey(openSSHPublicKey: "\(fields[0]) \(fields[1])"))
    }
}

extension PrivateKeyParser {
    /// "algorithm base64" of the public half of a private key (used by tests and diagnostics).
    static func publicKeyLine(openSSH text: String, passphrase: String?) throws -> String {
        String(openSSHPublicKey: try parse(openSSH: text, passphrase: passphrase).publicKey)
    }
}
