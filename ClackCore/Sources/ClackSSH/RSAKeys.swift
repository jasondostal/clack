import CommonCrypto
import Crypto
import _CryptoExtras
import Foundation
import NIOCore
import NIOSSH

// RSA private keys: the "ssh-rsa" key of an OpenSSH key file, and classic PEM files
// ("BEGIN RSA PRIVATE KEY", PKCS#1, optionally encrypted the old OpenSSL way with
// Proc-Type/DEK-Info) and unencrypted PKCS#8 ("BEGIN PRIVATE KEY"). Signing is done by
// the vendored swift-nio-ssh with rsa-sha2-512 or rsa-sha2-256, never SHA-1.

/// The numbers of an RSA private key, unsigned big-endian without leading zero bytes.
struct RSAKeyComponents: Equatable {
    var n: [UInt8]
    var e: [UInt8]
    var d: [UInt8]
    var p: [UInt8]
    var q: [UInt8]
    /// q⁻¹ mod p (PKCS#1's coefficient, OpenSSH's iqmp).
    var iqmp: [UInt8]

    static let minimumBits = 2048

    var bits: Int { RSAKeyComponents.bitLength(n) }

    static func bitLength(_ magnitude: [UInt8]) -> Int {
        guard let first = magnitude.first else { return 0 }
        return magnitude.count * 8 - first.leadingZeroBitCount
    }

    static func stripped<C: Collection>(_ bytes: C) -> [UInt8] where C.Element == UInt8 {
        Array(bytes.drop(while: { $0 == 0 }))
    }

    /// Refuses keys under 2048 bits, with a message for the person who has one.
    static func checkSize(_ bits: Int) throws {
        guard bits >= minimumBits else {
            throw PrivateKeyParser.Failure(message: "This RSA key is only \(bits) bits; Clack needs at least \(minimumBits). Make a new key (an Ed25519 key, `ssh-keygen -t ed25519`, is best).")
        }
    }

    func privateKey() throws -> NIOSSHPrivateKey {
        try Self.checkSize(bits)
        do {
            return try NIOSSHPrivateKey(rsaKey: _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q))
        } catch {
            throw PrivateKeyParser.Failure(message: "Could not read the RSA private key (\(error)).")
        }
    }

    /// The public key in SSH wire format: string "ssh-rsa", mpint e, mpint n.
    var publicKeyBlob: Data {
        var blob = Data()
        blob.appendSSHString(Data("ssh-rsa".utf8))
        blob.appendMPInt(e)
        blob.appendMPInt(n)
        return blob
    }

    // MARK: OpenSSH key files

    /// The fields after "ssh-rsa" in an openssh-key-v1 private section: n, e, d, iqmp, p, q.
    static func readOpenSSH(_ section: inout ByteBuffer) throws -> RSAKeyComponents {
        var fields: [[UInt8]] = []
        for _ in 0..<6 {
            guard let field = section.readSSHBytes() else { throw PrivateKeyParser.Failure(message: "Private key is corrupt (bad RSA layout).") }
            fields.append(stripped(field))
        }
        let key = RSAKeyComponents(n: fields[0], e: fields[1], d: fields[2], p: fields[4], q: fields[5], iqmp: fields[3])
        guard !key.n.isEmpty, !key.e.isEmpty, !key.d.isEmpty, !key.p.isEmpty, !key.q.isEmpty else {
            throw PrivateKeyParser.Failure(message: "Private key is corrupt (empty RSA component).")
        }
        return key
    }

    /// The number of bits of the "ssh-rsa" public key blob of a key file, nil if it isn't one.
    static func bits(publicKeyBlob blob: Data) -> Int? {
        var buffer = ByteBuffer(bytes: blob)
        guard buffer.readSSHStringValue() == "ssh-rsa", buffer.readSSHBytes() != nil, let n = buffer.readSSHBytes() else { return nil }
        return bitLength(stripped(n))
    }

    /// This key as an unencrypted openssh-key-v1 file, the layout `ssh-keygen -N ''` writes.
    func openSSHPrivateKey(comment: String, checkInt: UInt32 = .random(in: .min ... .max)) -> String {
        var section = Data()
        section.appendUInt32(checkInt)
        section.appendUInt32(checkInt)
        section.appendSSHString(Data("ssh-rsa".utf8))
        for field in [n, e, d, iqmp, p, q] { section.appendMPInt(field) }
        section.appendSSHString(Data((SSHKeyFormat.sanitizedComment(comment) ?? "").utf8))
        return SSHKeyFormat.openSSHFile(publicBlob: publicKeyBlob, privateSection: section)
    }
}

// MARK: - PEM and PKCS#8

/// A private key in PEM armour other than OpenSSH's own.
struct PEMPrivateKey {
    enum Kind: Equatable {
        /// "BEGIN RSA PRIVATE KEY": PKCS#1, maybe encrypted with Proc-Type / DEK-Info headers.
        case pkcs1RSA
        /// "BEGIN PRIVATE KEY": unencrypted PKCS#8.
        case pkcs8
        /// "BEGIN ENCRYPTED PRIVATE KEY": PKCS#8 with PBES2. Not supported.
        case encryptedPKCS8
        /// Any other PEM private key ("BEGIN EC PRIVATE KEY", "BEGIN DSA PRIVATE KEY", …).
        case other(String)
    }

    var kind: Kind
    var headers: [String: String]
    var body: Data

    /// nil when `text` isn't PEM-armoured, or is an OpenSSH key ("BEGIN OPENSSH PRIVATE KEY").
    init?(text: String) throws {
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, first.hasPrefix("-----BEGIN "), first.hasSuffix("-----") else { return nil }
        let label = String(first.dropFirst("-----BEGIN ".count).dropLast(5))
        guard label != "OPENSSH PRIVATE KEY" else { return nil }
        guard label.hasSuffix("PRIVATE KEY") else {
            throw PrivateKeyParser.Failure(message: "That is a \(label.lowercased()), not a private key.")
        }
        guard lines.last == "-----END \(label)-----" else {
            throw PrivateKeyParser.Failure(message: "Private key is incomplete (missing -----END \(label)-----).")
        }
        switch label {
        case "RSA PRIVATE KEY": kind = .pkcs1RSA
        case "PRIVATE KEY": kind = .pkcs8
        case "ENCRYPTED PRIVATE KEY": kind = .encryptedPKCS8
        default: kind = .other(label)
        }
        var headers: [String: String] = [:]
        var base64 = ""
        for line in lines.dropFirst().dropLast() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            } else {
                base64 += line
            }
        }
        guard let body = Data(base64Encoded: base64) else { throw PrivateKeyParser.Failure(message: "Private key is corrupt (bad base64).") }
        self.headers = headers
        self.body = body
    }

    var isEncrypted: Bool {
        kind == .encryptedPKCS8 || headers["Proc-Type"]?.contains("ENCRYPTED") == true
    }

    /// The RSA key inside. Encrypted PKCS#1 needs `passphrase`.
    func rsaComponents(passphrase: String?) throws -> RSAKeyComponents {
        switch kind {
        case .other(let label):
            throw PrivateKeyParser.Failure(message: "\(label.capitalized) files aren't supported; only RSA keys can be read in PEM form. Convert it to an OpenSSH key with `ssh-keygen -p -f <key>`.")
        case .encryptedPKCS8:
            throw PrivateKeyParser.Failure(message: "Encrypted PKCS#8 keys (BEGIN ENCRYPTED PRIVATE KEY) aren't supported. Convert it to an OpenSSH key with `ssh-keygen -p -f <key>`.")
        case .pkcs8:
            return try Self.parsePKCS8(body)
        case .pkcs1RSA:
            guard isEncrypted else { return try Self.parsePKCS1(body, wrongPassphrase: false) }
            guard let passphrase, !passphrase.isEmpty else {
                throw PrivateKeyParser.Failure(message: "Private key is encrypted; a passphrase is required.")
            }
            let plain = try LegacyPEMCipher(dekInfo: headers["DEK-Info"]).decrypt([UInt8](body), passphrase: passphrase)
            return try Self.parsePKCS1(Data(plain), wrongPassphrase: true)
        }
    }

    /// RSAPrivateKey ::= SEQUENCE { version, n, e, d, p, q, dp, dq, qinv } (RFC 8017 A.1.2).
    static func parsePKCS1(_ der: Data, wrongPassphrase: Bool) throws -> RSAKeyComponents {
        let corrupt = PrivateKeyParser.Failure(message: wrongPassphrase ? "Could not decrypt the private key: wrong passphrase?" : "Private key is corrupt (bad PKCS#1 structure in the PEM file).")
        var outer = DERReader(der)
        guard var sequence = outer.read(tag: 0x30), outer.isAtEnd else { throw corrupt }
        var integers: [[UInt8]] = []
        while !sequence.isAtEnd {
            guard let value = sequence.read(tag: 0x02) else { throw corrupt }
            integers.append(RSAKeyComponents.stripped(value.bytes))
        }
        guard integers.count == 9 else {
            throw integers.count > 9 && integers[0] == [1]
                ? PrivateKeyParser.Failure(message: "Multi-prime RSA keys aren't supported.") : corrupt
        }
        guard integers[0].isEmpty else { throw corrupt }  // version 0
        return RSAKeyComponents(n: integers[1], e: integers[2], d: integers[3], p: integers[4], q: integers[5], iqmp: integers[8])
    }

    /// PrivateKeyInfo ::= SEQUENCE { version, AlgorithmIdentifier, OCTET STRING key, ... } (RFC 5208).
    static func parsePKCS8(_ der: Data) throws -> RSAKeyComponents {
        let corrupt = PrivateKeyParser.Failure(message: "Private key is corrupt (bad PKCS#8 structure).")
        var outer = DERReader(der)
        guard var info = outer.read(tag: 0x30), info.read(tag: 0x02) != nil,
              var algorithm = info.read(tag: 0x30), let oid = algorithm.read(tag: 0x06),
              let key = info.read(tag: 0x04) else { throw corrupt }
        let rsaEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        guard oid.bytes == rsaEncryption else {
            throw PrivateKeyParser.Failure(message: "Only RSA keys can be read from a PKCS#8 file. Convert this one to an OpenSSH key with `ssh-keygen -p -f <key>`.")
        }
        return try parsePKCS1(Data(key.bytes), wrongPassphrase: false)
    }
}

/// Just enough DER for the structures above: definite lengths, no tag numbers over 30.
struct DERReader {
    private(set) var bytes: [UInt8]
    private var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }
    private init(_ slice: ArraySlice<UInt8>) { bytes = Array(slice) }

    var isAtEnd: Bool { offset >= bytes.count }

    /// The contents of the next element if it has `tag`, else nil (nothing consumed).
    mutating func read(tag: UInt8) -> DERReader? {
        var at = offset
        guard at < bytes.count, bytes[at] == tag else { return nil }
        at += 1
        guard at < bytes.count else { return nil }
        var length = Int(bytes[at])
        at += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count >= 1, count <= 4, at + count <= bytes.count else { return nil }
            length = 0
            for _ in 0..<count {
                length = length << 8 | Int(bytes[at])
                at += 1
            }
        }
        guard length >= 0, at + length <= bytes.count else { return nil }
        offset = at + length
        return DERReader(bytes[at..<(at + length)])
    }
}

/// OpenSSL's traditional PEM encryption: "DEK-Info: <cipher>,<hex IV>", the key from
/// EVP_BytesToKey(MD5, passphrase, first 8 bytes of the IV, 1 round), CBC with PKCS#7
/// padding. What `ssh-keygen -m PEM` and `openssl genrsa -aes256` write.
struct LegacyPEMCipher {
    let name: String
    let algorithm: CCAlgorithm
    let keyLength: Int
    let iv: [UInt8]

    static let supportedNames = ["AES-128-CBC", "AES-192-CBC", "AES-256-CBC", "DES-EDE3-CBC"]

    init(dekInfo: String?) throws {
        guard let dekInfo else { throw PrivateKeyParser.Failure(message: "Private key is corrupt (encrypted, but no DEK-Info header).") }
        let parts = dekInfo.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { throw PrivateKeyParser.Failure(message: "Private key is corrupt (bad DEK-Info header).") }
        name = parts[0].uppercased()
        let ivLength: Int
        switch name {
        case "AES-128-CBC": (algorithm, keyLength, ivLength) = (CCAlgorithm(kCCAlgorithmAES), 16, 16)
        case "AES-192-CBC": (algorithm, keyLength, ivLength) = (CCAlgorithm(kCCAlgorithmAES), 24, 16)
        case "AES-256-CBC": (algorithm, keyLength, ivLength) = (CCAlgorithm(kCCAlgorithmAES), 32, 16)
        case "DES-EDE3-CBC": (algorithm, keyLength, ivLength) = (CCAlgorithm(kCCAlgorithm3DES), 24, 8)
        default:
            throw PrivateKeyParser.Failure(message: "Private key is encrypted with \(parts[0]), which is not supported (\(Self.supportedNames.joined(separator: ", ")) are). Convert it with `ssh-keygen -p -f <key>`.")
        }
        var iv: [UInt8] = []
        var hex = Substring(parts[1])
        while hex.count >= 2, let byte = UInt8(hex.prefix(2), radix: 16) {
            iv.append(byte)
            hex = hex.dropFirst(2)
        }
        guard hex.isEmpty, iv.count == ivLength else { throw PrivateKeyParser.Failure(message: "Private key is corrupt (bad IV in DEK-Info).") }
        self.iv = iv
    }

    static func bytesToKey(passphrase: [UInt8], salt: [UInt8], length: Int) -> [UInt8] {
        var derived: [UInt8] = []
        var previous: [UInt8] = []
        while derived.count < length {
            previous = [UInt8](Insecure.MD5.hash(data: previous + passphrase + salt))
            derived += previous
        }
        return Array(derived.prefix(length))
    }

    func decrypt(_ ciphertext: [UInt8], passphrase: String) throws -> [UInt8] {
        let wrong = PrivateKeyParser.Failure(message: "Could not decrypt the private key: wrong passphrase?")
        let key = Self.bytesToKey(passphrase: Array(passphrase.utf8), salt: Array(iv.prefix(8)), length: keyLength)
        var output = [UInt8](repeating: 0, count: ciphertext.count + 32)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), algorithm, CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, ciphertext, ciphertext.count, &output, output.count, &moved)
        guard status == kCCSuccess else {
            if status == kCCDecodeError || status == kCCAlignmentError { throw wrong }
            throw PrivateKeyParser.Failure(message: "Could not decrypt the private key (CommonCrypto status \(status)).")
        }
        return Array(output.prefix(moved))
    }
}

extension Data {
    /// An SSH mpint of a non-negative magnitude (RFC 4251 §5).
    mutating func appendMPInt(_ magnitude: [UInt8]) {
        let trimmed = RSAKeyComponents.stripped(magnitude)
        if let first = trimmed.first, first & 0x80 != 0 {
            appendSSHString(Data([0]) + trimmed)
        } else {
            appendSSHString(Data(trimmed))
        }
    }
}
