//===----------------------------------------------------------------------===//
//
// CLACK PATCH (RSA): this whole file is added by Clack; it is not part of upstream
// swift-nio-ssh. See PATCHES.md at the root of this vendored copy.
//
// RSA keys and the two SHA-2 RSA signature algorithms of RFC 8332 (rsa-sha2-256,
// rsa-sha2-512), on swift-crypto's _CryptoExtras RSA. SHA-1 `ssh-rsa` signatures are
// never made and never accepted. Keys shorter than 2048 bits are refused.
//
// Licensed under Apache License v2.0, like the rest of this package.
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
@preconcurrency import _CryptoExtras
import NIOCore
import NIOFoundationCompat

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A SHA-2 RSA signature algorithm (RFC 8332).
internal enum RSASignatureAlgorithm: Hashable, Sendable {
    case sha256
    case sha512

    static let sha256Name = "rsa-sha2-256"
    static let sha512Name = "rsa-sha2-512"

    var name: String { self == .sha512 ? Self.sha512Name : Self.sha256Name }

    init?<Bytes: Collection>(name bytes: Bytes) where Bytes.Element == UInt8 {
        if bytes.elementsEqual(Self.sha512Name.utf8) {
            self = .sha512
        } else if bytes.elementsEqual(Self.sha256Name.utf8) {
            self = .sha256
        } else {
            return nil
        }
    }

    /// The algorithm to sign a user auth request with, from the server's `server-sig-algs`
    /// extension (RFC 8308). `nil`: the server sent no EXT_INFO; every server that does
    /// SHA-2 RSA at all does rsa-sha2-512, so that is used.
    static func forUserAuthentication(serverSignatureAlgorithms: [Substring]?) throws -> RSASignatureAlgorithm {
        guard let algorithms = serverSignatureAlgorithms else { return .sha512 }
        if algorithms.contains(Substring(sha512Name)) { return .sha512 }
        if algorithms.contains(Substring(sha256Name)) { return .sha256 }
        throw NIOSSHError.noCommonRSASignatureAlgorithm(serverAlgorithms: algorithms)
    }
}

internal enum RSAKeys {
    static let minimumBits = 2048

    /// The host key algorithms an RSA host key can be used with, client preference order.
    static let hostKeyAlgorithms: [Substring] = [Substring(RSASignatureAlgorithm.sha512Name), Substring(RSASignatureAlgorithm.sha256Name)]

    static func checkSize(_ bits: Int) throws {
        guard bits >= minimumBits else { throw NIOSSHError.rsaKeyTooSmall(bits: bits) }
    }

    static func sign<Message: DataProtocol>(
        _ message: Message,
        with key: _RSA.Signing.PrivateKey,
        algorithm: RSASignatureAlgorithm
    ) throws -> NIOSSHSignature {
        let signature: _RSA.Signing.RSASignature
        switch algorithm {
        case .sha256:
            signature = try key.signature(for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5)
        case .sha512:
            signature = try key.signature(for: SHA512.hash(data: message), padding: .insecurePKCS1v1_5)
        }
        return NIOSSHSignature(backingSignature: .rsa(algorithm, .data(signature.rawRepresentation)))
    }

    static func isValidSignature<Message: DataProtocol>(
        _ signatureBytes: NIOSSHSignature.BackingSignature.RawBytes,
        algorithm: RSASignatureAlgorithm,
        for message: Message,
        key: _RSA.Signing.PublicKey
    ) -> Bool {
        // RFC 8332 §3: the signature is as long as the modulus; tolerate a peer that
        // dropped leading zero bytes by putting them back.
        var bytes: [UInt8]
        switch signatureBytes {
        case .byteBuffer(let buffer): bytes = Array(buffer.readableBytesView)
        case .data(let data): bytes = Array(data)
        }
        let length = (key.keySizeInBits + 7) / 8
        guard bytes.count <= length else { return false }
        if bytes.count < length { bytes = [UInt8](repeating: 0, count: length - bytes.count) + bytes }
        let signature = _RSA.Signing.RSASignature(rawRepresentation: bytes)
        switch algorithm {
        case .sha256:
            return key.isValidSignature(signature, for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5)
        case .sha512:
            return key.isValidSignature(signature, for: SHA512.hash(data: message), padding: .insecurePKCS1v1_5)
        }
    }

    static func publicKeyBytesEqual(_ lhs: _RSA.Signing.PublicKey, _ rhs: _RSA.Signing.PublicKey) -> Bool {
        lhs.pkcs1DERRepresentation == rhs.pkcs1DERRepresentation
    }
}

extension NIOSSHPrivateKey {
    /// An RSA private key, for user authentication with rsa-sha2-512 / rsa-sha2-256
    /// (chosen from the server's `server-sig-algs`), or as a server host key
    /// (rsa-sha2-512 only). Throws for keys shorter than 2048 bits.
    public init(rsaKey key: _RSA.Signing.PrivateKey) throws {
        try RSAKeys.checkSize(key.keySizeInBits)
        self.backingKey = .rsa(key)
    }
}

extension NIOSSHPublicKey {
    /// The prefix of an RSA public key (also its key format name in the wire format).
    internal static let rsaPublicKeyPrefix = "ssh-rsa".utf8

    /// Whether an RSA host key `self` may be used with the negotiated host key algorithm,
    /// given the signature the server made (RFC 8332 §3: its name must be the negotiated one).
    internal func isRSAKey(usableWith hostKeyAlgorithm: Substring, signature: NIOSSHSignature) -> Bool {
        guard case .rsa = self.backingKey, case .rsa(let algorithm, _) = signature.backingSignature else {
            return false
        }
        return algorithm.name == hostKeyAlgorithm
    }
}

extension NIOSSHSignature {
    /// The SHA-2 RSA algorithm of an RSA signature; nil for every other kind.
    internal var rsaAlgorithm: RSASignatureAlgorithm? {
        if case .rsa(let algorithm, _) = self.backingSignature { return algorithm }
        return nil
    }
}

extension ByteBuffer {
    /// `mpint e, mpint n` (RFC 4253 §6.6), without the "ssh-rsa" prefix.
    internal mutating func writeRSAPublicKey(baseKey: _RSA.Signing.PublicKey) -> Int {
        // The primitives of a key we hold always exist; an empty one would only be a bug.
        let primitives = try? baseKey.getKeyPrimitives()
        var written = 0
        written += self.writePositiveMPInt(primitives?.publicExponent ?? Data())
        written += self.writePositiveMPInt(primitives?.modulus ?? Data())
        return written
    }

    /// Reads `mpint e, mpint n`. Not safe to call from arbitrary code: relies on the caller
    /// rewinding on failure.
    internal mutating func readRSAPublicKey() throws -> NIOSSHPublicKey? {
        guard let e = self.readSSHString(), let n = self.readSSHString() else {
            return nil
        }
        let exponent = Array(e.readableBytesView.drop(while: { $0 == 0 }))
        let modulus = Array(n.readableBytesView.drop(while: { $0 == 0 }))
        guard !exponent.isEmpty, !modulus.isEmpty else {
            throw NIOSSHError.invalidSSHMessage(reason: "empty RSA key component")
        }
        let bits = modulus.count * 8 - modulus[0].leadingZeroBitCount
        try RSAKeys.checkSize(bits)
        let key = try _RSA.Signing.PublicKey(n: modulus, e: exponent)
        return NIOSSHPublicKey(backingKey: .rsa(key))
    }

    internal mutating func writeRSASignature(
        algorithm: RSASignatureAlgorithm,
        signatureBytes: NIOSSHSignature.BackingSignature.RawBytes
    ) -> Int {
        var written = self.writeSSHString(algorithm.name.utf8)
        switch signatureBytes {
        case .byteBuffer(var buffer):
            written += self.writeSSHString(&buffer)
        case .data(let data):
            written += self.writeSSHString(data)
        }
        return written
    }

    /// Reads the signature blob after its algorithm name. Not safe to call from arbitrary
    /// code: relies on the caller rewinding on failure.
    internal mutating func readRSASignature(algorithm: RSASignatureAlgorithm) -> NIOSSHSignature? {
        guard let bytes = self.readSSHString() else { return nil }
        return NIOSSHSignature(backingSignature: .rsa(algorithm, .byteBuffer(bytes)))
    }
}
