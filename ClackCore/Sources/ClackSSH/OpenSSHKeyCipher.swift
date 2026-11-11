import CommonCrypto
import Crypto
import Foundation

// Decryption of passphrase-protected OpenSSH private keys ("openssh-key-v1", see OpenSSH's
// PROTOCOL.key): bcrypt_pbkdf derives key+IV from the passphrase, then a symmetric cipher
// decrypts the private section. AES comes from the OS (CommonCrypto / CryptoKit); only the
// bcrypt KDF, which no system library exposes, is implemented here, following OpenBSD's
// bcrypt_pbkdf.c and blf.c. It is checked against keys made by ssh-keygen in the tests.

// MARK: - bcrypt_pbkdf

enum BcryptPBKDF {
    /// OpenBSD `bcrypt_pbkdf(pass, salt, rounds) -> key[keyLength]`.
    static func derive(password: [UInt8], salt: [UInt8], rounds: Int, keyLength: Int) -> [UInt8]? {
        let blockSize = 32
        guard rounds >= 1, !password.isEmpty, !salt.isEmpty, keyLength > 0, keyLength <= blockSize * blockSize else {
            return nil
        }
        let stride = (keyLength + blockSize - 1) / blockSize
        var amount = (keyLength + stride - 1) / stride
        let sha2pass = [UInt8](SHA512.hash(data: password))
        var key = [UInt8](repeating: 0, count: keyLength)
        var remaining = keyLength
        var count: UInt32 = 1
        while remaining > 0 {
            var countSalt = salt
            countSalt += [UInt8(count >> 24 & 0xFF), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)]
            var tmp = hash(sha2pass: sha2pass, sha2salt: [UInt8](SHA512.hash(data: countSalt)))
            var out = tmp
            for _ in 1..<rounds {
                tmp = hash(sha2pass: sha2pass, sha2salt: [UInt8](SHA512.hash(data: tmp)))
                for j in 0..<out.count { out[j] ^= tmp[j] }
            }
            // The pbkdf2 deviation: output bytes are spread across the key, not concatenated.
            amount = min(amount, remaining)
            var written = 0
            for i in 0..<amount {
                let dest = i * stride + Int(count - 1)
                if dest >= keyLength { break }
                key[dest] = out[i]
                written += 1
            }
            remaining -= written
            count += 1
        }
        return key
    }

    /// `bcrypt_hash`: 32 bytes from SHA-512(pass) and SHA-512(salt).
    static func hash(sha2pass: [UInt8], sha2salt: [UInt8]) -> [UInt8] {
        var state = BlowfishTables.initial
        var cdata = [UInt32](repeating: 0, count: 8)
        state.withUnsafeMutableBufferPointer { st in
            let st = st.baseAddress!
            EksBlowfish.expandState(st, data: sha2salt, key: sha2pass)
            for _ in 0..<64 {
                EksBlowfish.expand0State(st, key: sha2salt)
                EksBlowfish.expand0State(st, key: sha2pass)
            }
            let magic = Array("OxychromaticBlowfishSwatDynamite".utf8)
            var j = 0
            for i in 0..<8 { cdata[i] = EksBlowfish.streamToWord(magic, &j) }
            for _ in 0..<64 {
                for block in 0..<4 {
                    var l = cdata[2 * block]
                    var r = cdata[2 * block + 1]
                    EksBlowfish.encipher(st, &l, &r)
                    cdata[2 * block] = l
                    cdata[2 * block + 1] = r
                }
            }
        }
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            out[4 * i + 3] = UInt8(cdata[i] >> 24 & 0xFF)
            out[4 * i + 2] = UInt8(cdata[i] >> 16 & 0xFF)
            out[4 * i + 1] = UInt8(cdata[i] >> 8 & 0xFF)
            out[4 * i + 0] = UInt8(cdata[i] & 0xFF)
        }
        return out
    }
}

/// Blowfish with the "expensive key schedule" bcrypt needs. State layout: P[0..<18], then the
/// four S-boxes back to back at offset 18.
enum EksBlowfish {
    @inline(__always)
    private static func f(_ s: UnsafeMutablePointer<UInt32>, _ x: UInt32) -> UInt32 {
        ((s[Int(x >> 24)] &+ s[0x100 + Int(x >> 16 & 0xFF)]) ^ s[0x200 + Int(x >> 8 & 0xFF)]) &+ s[0x300 + Int(x & 0xFF)]
    }

    @inline(__always)
    static func encipher(_ st: UnsafeMutablePointer<UInt32>, _ left: inout UInt32, _ right: inout UInt32) {
        let s = st + 18
        var xl = left ^ st[0]
        var xr = right
        var i = 1
        while i <= 16 {
            xr ^= f(s, xl) ^ st[i]
            xl ^= f(s, xr) ^ st[i + 1]
            i += 2
        }
        left = xr ^ st[17]
        right = xl
    }

    /// Next 4 bytes of `data` as a big-endian word, wrapping around.
    @inline(__always)
    static func streamToWord(_ data: [UInt8], _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if position >= data.count { position = 0 }
            word = word << 8 | UInt32(data[position])
            position += 1
        }
        return word
    }

    static func expand0State(_ st: UnsafeMutablePointer<UInt32>, key: [UInt8]) {
        var j = 0
        for i in 0..<18 { st[i] ^= streamToWord(key, &j) }
        var l: UInt32 = 0
        var r: UInt32 = 0
        var i = 0
        while i < 1042 {
            encipher(st, &l, &r)
            st[i] = l
            st[i + 1] = r
            i += 2
        }
    }

    static func expandState(_ st: UnsafeMutablePointer<UInt32>, data: [UInt8], key: [UInt8]) {
        var j = 0
        for i in 0..<18 { st[i] ^= streamToWord(key, &j) }
        j = 0
        var l: UInt32 = 0
        var r: UInt32 = 0
        var i = 0
        while i < 1042 {
            l ^= streamToWord(data, &j)
            r ^= streamToWord(data, &j)
            encipher(st, &l, &r)
            st[i] = l
            st[i + 1] = r
            i += 2
        }
    }
}

// MARK: - Ciphers

/// The ciphers `ssh-keygen -Z` can use for a private key file, minus chacha20-poly1305.
struct OpenSSHKeyCipher {
    enum Mode { case ctr, cbc, gcm }

    let name: String
    let mode: Mode
    let keyLength: Int
    let ivLength: Int
    /// Bytes of authentication tag stored after the encrypted section (GCM only).
    var tagLength: Int { mode == .gcm ? 16 : 0 }
    var blockSize: Int { 16 }

    static let supportedNames = [
        "aes256-ctr", "aes192-ctr", "aes128-ctr",
        "aes256-cbc", "aes192-cbc", "aes128-cbc",
        "aes256-gcm@openssh.com", "aes128-gcm@openssh.com",
    ]

    init?(name: String) {
        self.name = name
        switch name {
        case "aes128-ctr": (mode, keyLength, ivLength) = (.ctr, 16, 16)
        case "aes192-ctr": (mode, keyLength, ivLength) = (.ctr, 24, 16)
        case "aes256-ctr": (mode, keyLength, ivLength) = (.ctr, 32, 16)
        case "aes128-cbc": (mode, keyLength, ivLength) = (.cbc, 16, 16)
        case "aes192-cbc": (mode, keyLength, ivLength) = (.cbc, 24, 16)
        case "aes256-cbc": (mode, keyLength, ivLength) = (.cbc, 32, 16)
        case "aes128-gcm@openssh.com": (mode, keyLength, ivLength) = (.gcm, 16, 12)
        case "aes256-gcm@openssh.com": (mode, keyLength, ivLength) = (.gcm, 32, 12)
        default: return nil
        }
    }

    struct AuthenticationFailed: Error {}

    /// Decrypts `ciphertext` (a whole number of blocks). Throws `AuthenticationFailed` when a
    /// GCM tag does not verify, which for a key file means the passphrase is wrong.
    func decrypt(_ ciphertext: [UInt8], tag: [UInt8], keyAndIV: [UInt8]) throws -> [UInt8] {
        precondition(keyAndIV.count == keyLength + ivLength)
        let key = Array(keyAndIV[0..<keyLength])
        let iv = Array(keyAndIV[keyLength...])
        switch mode {
        case .gcm:
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
            do {
                return [UInt8](try AES.GCM.open(box, using: SymmetricKey(data: key)))
            } catch {
                throw AuthenticationFailed()
            }
        case .ctr, .cbc:
            return try Self.commonCrypto(mode == .ctr ? CCMode(kCCModeCTR) : CCMode(kCCModeCBC), ciphertext, key: key, iv: iv)
        }
    }

    private static func commonCrypto(_ mode: CCMode, _ input: [UInt8], key: [UInt8], iv: [UInt8]) throws -> [UInt8] {
        var cryptor: CCCryptorRef?
        let options = mode == CCMode(kCCModeCTR) ? CCModeOptions(kCCModeOptionCTR_BE) : 0
        var status = CCCryptorCreateWithMode(
            CCOperation(kCCDecrypt), mode, CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            iv, key, key.count, nil, 0, 0, options, &cryptor
        )
        guard status == kCCSuccess, let cryptor else { throw PrivateKeyParser.Failure(message: "Could not set up AES (CommonCrypto status \(status)).") }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        status = CCCryptorUpdate(cryptor, input, input.count, &output, output.count, &moved)
        guard status == kCCSuccess, moved == input.count else {
            throw PrivateKeyParser.Failure(message: "AES decryption failed (CommonCrypto status \(status)).")
        }
        return output
    }
}
