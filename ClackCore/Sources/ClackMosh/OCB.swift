// AES-OCB (OCB3) authenticated encryption, implemented from RFC 7253 sections 4.1-4.3.
//
// Protocol facts this relies on (mosh's parameter set):
// - AES-128 (the session key is 16 octets).
// - 96-bit (12-octet) nonce.
// - 128-bit (16-octet) tag, appended to the ciphertext.
// - No associated data on the wire (HASH(K, "") is all zeros); AD support is kept
//   only so the RFC's Appendix A vectors can be checked.
//
// The block cipher is the OS's AES (CommonCrypto, ECB on single blocks); everything
// above the block cipher (offsets, checksum, tag) is ours.

import CommonCrypto
import Foundation

/// A 128-bit block as two big-endian halves, so XOR and doubling are cheap.
struct Block128: Equatable {
    var hi: UInt64
    var lo: UInt64

    static let zero = Block128(hi: 0, lo: 0)

    init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// Reads 16 bytes starting at `offset`.
    init(_ bytes: UnsafeRawBufferPointer, at offset: Int) {
        var h: UInt64 = 0
        var l: UInt64 = 0
        for i in 0..<8 { h = (h << 8) | UInt64(bytes[offset + i]) }
        for i in 8..<16 { l = (l << 8) | UInt64(bytes[offset + i]) }
        self.hi = h
        self.lo = l
    }

    var bytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { out[i] = UInt8(truncatingIfNeeded: hi >> (56 - 8 * i)) }
        for i in 0..<8 { out[8 + i] = UInt8(truncatingIfNeeded: lo >> (56 - 8 * i)) }
        return out
    }

    static func ^ (a: Block128, b: Block128) -> Block128 {
        Block128(hi: a.hi ^ b.hi, lo: a.lo ^ b.lo)
    }

    /// RFC 7253 `double`: multiply by x in GF(2^128) with the polynomial x^128+x^7+x^2+x+1.
    var doubled: Block128 {
        let carry = hi >> 63
        return Block128(hi: (hi << 1) | (lo >> 63), lo: (lo << 1) ^ (carry * 0x87))
    }
}

/// Raw AES on single 16-byte blocks, from CommonCrypto.
final class AESBlockCipher: @unchecked Sendable {
    private var encryptor: CCCryptorRef?
    private var decryptor: CCCryptorRef?

    init(key: [UInt8]) throws {
        guard [16, 24, 32].contains(key.count) else { throw OCBError.badKey }
        var enc: CCCryptorRef?
        var dec: CCCryptorRef?
        let s1 = CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, key.count, nil, &enc)
        let s2 = CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, key.count, nil, &dec)
        guard s1 == kCCSuccess, s2 == kCCSuccess else {
            if let enc { CCCryptorRelease(enc) }
            if let dec { CCCryptorRelease(dec) }
            throw OCBError.badKey
        }
        encryptor = enc
        decryptor = dec
    }

    deinit {
        if let encryptor { CCCryptorRelease(encryptor) }
        if let decryptor { CCCryptorRelease(decryptor) }
    }

    func encipher(_ block: Block128) -> Block128 { run(encryptor, block) }
    func decipher(_ block: Block128) -> Block128 { run(decryptor, block) }

    private func run(_ cryptor: CCCryptorRef?, _ block: Block128) -> Block128 {
        let input = block.bytes
        var output = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCryptorUpdate(cryptor, input, 16, &output, 16, &moved)
        precondition(status == kCCSuccess && moved == 16, "AES block operation failed")
        return output.withUnsafeBytes { Block128($0, at: 0) }
    }
}

enum OCBError: Error, Equatable {
    case badKey
    case badNonce
    case authenticationFailed
}

/// OCB with a 128-bit tag over AES.
final class AESOCB: @unchecked Sendable {
    static let tagLength = 16

    private let aes: AESBlockCipher
    private let lStar: Block128
    private let lDollar: Block128
    /// L_0, L_1, ... (L_i is used for block numbers with i trailing zero bits).
    private let l: [Block128]

    init(key: [UInt8]) throws {
        aes = try AESBlockCipher(key: key)
        lStar = aes.encipher(.zero)
        lDollar = lStar.doubled
        var table: [Block128] = [lDollar.doubled]
        // 2^40 blocks is far beyond any datagram; ntz(i) for i < 2^40 is < 40.
        for _ in 1..<40 { table.append(table[table.count - 1].doubled) }
        l = table
    }

    // MARK: Public operations

    /// Returns ciphertext || 16-byte tag.
    func seal(nonce: [UInt8], associatedData: [UInt8] = [], plaintext: [UInt8]) throws -> [UInt8] {
        var offset = try initialOffset(nonce: nonce)
        var checksum = Block128.zero
        var out = [UInt8]()
        out.reserveCapacity(plaintext.count + Self.tagLength)
        let fullBlocks = plaintext.count / 16
        let tail = plaintext.count % 16

        plaintext.withUnsafeBytes { p in
            for i in 0..<fullBlocks {
                offset = offset ^ l[(i + 1).trailingZeroBitCount]
                let block = Block128(p, at: i * 16)
                out += (offset ^ aes.encipher(block ^ offset)).bytes
                checksum = checksum ^ block
            }
            if tail > 0 {
                offset = offset ^ lStar
                let pad = aes.encipher(offset).bytes
                for j in 0..<tail { out.append(p[fullBlocks * 16 + j] ^ pad[j]) }
                checksum = checksum ^ Self.paddedPartial(p, at: fullBlocks * 16, count: tail)
            }
        }
        let tag = aes.encipher(checksum ^ offset ^ lDollar) ^ hash(associatedData)
        out += tag.bytes
        return out
    }

    /// Verifies the trailing tag and returns the plaintext, or throws `authenticationFailed`.
    func open(nonce: [UInt8], associatedData: [UInt8] = [], ciphertext sealed: [UInt8]) throws -> [UInt8] {
        guard sealed.count >= Self.tagLength else { throw OCBError.authenticationFailed }
        var offset = try initialOffset(nonce: nonce)
        var checksum = Block128.zero
        let bodyLength = sealed.count - Self.tagLength
        let fullBlocks = bodyLength / 16
        let tail = bodyLength % 16
        var out = [UInt8]()
        out.reserveCapacity(bodyLength)

        sealed.withUnsafeBytes { c in
            for i in 0..<fullBlocks {
                offset = offset ^ l[(i + 1).trailingZeroBitCount]
                let plain = offset ^ aes.decipher(Block128(c, at: i * 16) ^ offset)
                out += plain.bytes
                checksum = checksum ^ plain
            }
            if tail > 0 {
                offset = offset ^ lStar
                let pad = aes.encipher(offset).bytes
                var partial = [UInt8](repeating: 0, count: tail)
                for j in 0..<tail { partial[j] = c[fullBlocks * 16 + j] ^ pad[j] }
                out += partial
                checksum = checksum ^ partial.withUnsafeBytes { Self.paddedPartial($0, at: 0, count: tail) }
            }
        }
        let expected = (aes.encipher(checksum ^ offset ^ lDollar) ^ hash(associatedData)).bytes
        // Constant-time comparison of the tag.
        var difference: UInt8 = 0
        for i in 0..<Self.tagLength { difference |= expected[i] ^ sealed[bodyLength + i] }
        guard difference == 0 else { throw OCBError.authenticationFailed }
        return out
    }

    // MARK: Internals

    /// Nonce = num2str(TAGLEN mod 128, 7) || zeros || 1 || N; then Ktop/Stretch/bottom.
    private func initialOffset(nonce: [UInt8]) throws -> Block128 {
        guard (1...15).contains(nonce.count) else { throw OCBError.badNonce }
        var formatted = [UInt8](repeating: 0, count: 16)
        // TAGLEN mod 128 == 0 for a 128-bit tag, so the leading 7 bits stay zero.
        formatted[15 - nonce.count] |= 0x01
        for (i, byte) in nonce.enumerated() { formatted[16 - nonce.count + i] = byte }
        let bottom = Int(formatted[15] & 0x3F)
        formatted[15] &= 0xC0
        let ktop = aes.encipher(formatted.withUnsafeBytes { Block128($0, at: 0) })
        // Stretch = Ktop || (Ktop[1..64] xor Ktop[9..72]): 192 bits as three words.
        let w0 = ktop.hi
        let w1 = ktop.lo
        let w2 = ktop.hi ^ ((ktop.hi << 8) | (ktop.lo >> 56))
        if bottom == 0 { return Block128(hi: w0, lo: w1) }
        return Block128(
            hi: (w0 << UInt64(bottom)) | (w1 >> UInt64(64 - bottom)),
            lo: (w1 << UInt64(bottom)) | (w2 >> UInt64(64 - bottom))
        )
    }

    /// RFC 7253 HASH over the associated data. All zeros for empty AD (mosh's case).
    private func hash(_ ad: [UInt8]) -> Block128 {
        if ad.isEmpty { return .zero }
        var sum = Block128.zero
        var offset = Block128.zero
        let fullBlocks = ad.count / 16
        let tail = ad.count % 16
        ad.withUnsafeBytes { a in
            for i in 0..<fullBlocks {
                offset = offset ^ l[(i + 1).trailingZeroBitCount]
                sum = sum ^ aes.encipher(Block128(a, at: i * 16) ^ offset)
            }
            if tail > 0 {
                offset = offset ^ lStar
                sum = sum ^ aes.encipher(Self.paddedPartial(a, at: fullBlocks * 16, count: tail) ^ offset)
            }
        }
        return sum
    }

    /// X || 1 || zeros, for a partial block X of `count` (< 16) bytes.
    private static func paddedPartial(_ bytes: UnsafeRawBufferPointer, at offset: Int, count: Int) -> Block128 {
        var buffer = [UInt8](repeating: 0, count: 16)
        for i in 0..<count { buffer[i] = bytes[offset + i] }
        buffer[count] = 0x80
        return buffer.withUnsafeBytes { Block128($0, at: 0) }
    }
}
