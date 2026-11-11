import Foundation

/// Reads the unencrypted header of an OpenSSH private key ("openssh-key-v1"):
/// enough to tell whether it needs a passphrase, without decrypting anything.
enum OpenSSHKeyInfo {
    /// True when the key is encrypted (cipher other than "none"). False for an
    /// unencrypted key and for anything that doesn't parse (the transport reports those).
    static func isEncrypted(_ text: String) -> Bool {
        guard let cipher = cipherName(text) else { return false }
        return cipher != "none"
    }

    static func cipherName(_ text: String) -> String? {
        let body = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
            .joined()
        guard let data = Data(base64Encoded: body) else { return nil }
        let magic = Array("openssh-key-v1".utf8) + [0]
        let bytes = [UInt8](data)
        guard bytes.count > magic.count + 4, Array(bytes[0..<magic.count]) == magic else { return nil }
        var offset = magic.count
        let length = bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard length > 0, length < 64, offset + length <= bytes.count else { return nil }
        return String(decoding: bytes[offset..<offset + length], as: UTF8.self)
    }
}
