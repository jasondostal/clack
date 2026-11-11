import Crypto
import _CryptoExtras
import Foundation
import NIOCore
import NIOEmbedded
import XCTest
@testable import NIOSSH

/// The vendored swift-nio-ssh patch (Vendor/swift-nio-ssh/PATCHES.md) at the byte level:
/// RSA signature and user auth encodings (RFC 8332), server-sig-algs (RFC 8308), and the
/// keyboard-interactive messages (RFC 4256), each against bytes laid out by hand from the
/// RFC, not by the code under test.
final class NIOSSHPatchTests: XCTestCase {
    private static let rsaKey = try! _RSA.Signing.PrivateKey(keySize: .bits2048)

    // MARK: Byte helpers

    private func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }

    private func string(_ bytes: [UInt8]) -> [UInt8] {
        let n = UInt32(bytes.count)
        return [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] + bytes
    }

    private func uint32(_ n: UInt32) -> [UInt8] {
        [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
    }

    private func message(_ bytes: [UInt8]) throws -> SSHMessage? {
        var buffer = ByteBuffer(bytes: bytes)
        let message = try buffer.readSSHMessage()
        XCTAssertEqual(buffer.readableBytes, 0, "the whole message is consumed")
        return message
    }

    private func bytes(_ message: SSHMessage) -> [UInt8] {
        var buffer = ByteBuffer()
        buffer.writeSSHMessage(message)
        return Array(buffer.readableBytesView)
    }

    // MARK: RSA (RFC 8332)

    /// An RSA public key is "ssh-rsa", mpint e, mpint n (RFC 4253 §6.6), as ssh-keygen prints it.
    func testRSAPublicKeyWireFormat() throws {
        let key = try NIOSSHPrivateKey(rsaKey: Self.rsaKey)
        var buffer = ByteBuffer()
        buffer.writeSSHHostKey(key.publicKey)
        let primitives = try Self.rsaKey.publicKey.getKeyPrimitives()
        let n = Array(primitives.modulus.drop(while: { $0 == 0 }))
        let e = Array(primitives.publicExponent.drop(while: { $0 == 0 }))
        XCTAssertEqual(Array(buffer.readableBytesView),
                       string("ssh-rsa") + string(e) + string((n.first! & 0x80) != 0 ? [0] + n : n))
        let reread = try XCTUnwrap(try buffer.readSSHHostKey())
        XCTAssertEqual(reread, key.publicKey)
        XCTAssertTrue(String(openSSHPublicKey: reread).hasPrefix("ssh-rsa AAAAB3NzaC1yc2E"))
    }

    /// A user auth signature: string "rsa-sha2-512", string s (modulus-sized PKCS#1 v1.5 over
    /// SHA-512 of the payload), and the payload names rsa-sha2-512 too (RFC 8332 §3.2).
    func testRSAUserAuthRequestNamesTheSHA2Algorithm() throws {
        let key = try NIOSSHPrivateKey(rsaKey: Self.rsaKey)
        let session = ByteBuffer(bytes: Array(repeating: 7, count: 32))
        for (serverAlgorithms, expected): ([Substring]?, String) in [
            (nil, "rsa-sha2-512"),
            (["ssh-ed25519", "rsa-sha2-256", "rsa-sha2-512"], "rsa-sha2-512"),
            (["rsa-sha2-256", "ssh-rsa"], "rsa-sha2-256"),
        ] {
            let offer = NIOSSHUserAuthenticationOffer(username: "tester", serviceName: "ssh-connection",
                                                      offer: .privateKey(.init(privateKey: key)))
            let request = try SSHMessage.UserAuthRequestMessage(request: offer, sessionID: session,
                                                                serverSignatureAlgorithms: serverAlgorithms)
            var wire = ByteBuffer(bytes: bytes(.userAuthRequest(request)))
            XCTAssertEqual(wire.readInteger(as: UInt8.self), 50)
            XCTAssertEqual(wire.readSSHStringAsString(), "tester")
            XCTAssertEqual(wire.readSSHStringAsString(), "ssh-connection")
            XCTAssertEqual(wire.readSSHStringAsString(), "publickey")
            XCTAssertEqual(wire.readSSHBoolean(), true)
            XCTAssertEqual(wire.readSSHStringAsString(), expected, "\(String(describing: serverAlgorithms))")
            var keyBlob = try XCTUnwrap(wire.readSSHString())
            XCTAssertEqual(keyBlob.readSSHStringAsString(), "ssh-rsa", "the key itself is still an ssh-rsa key")
            var signature = try XCTUnwrap(wire.readSSHString())
            XCTAssertEqual(signature.readSSHStringAsString(), expected)
            let raw = try XCTUnwrap(signature.readSSHString())
            XCTAssertEqual(raw.readableBytes, 256, "as long as the 2048-bit modulus")
            XCTAssertEqual(wire.readableBytes, 0)

            // Verify independently: the payload of RFC 4252 §7, signed PKCS#1 v1.5.
            var payload = ByteBuffer()
            payload.writeBytes(string(Array(session.readableBytesView)))
            payload.writeInteger(UInt8(50))
            payload.writeBytes(string("tester") + string("ssh-connection") + string("publickey") + [1] + string(expected))
            var blob = ByteBuffer()
            blob.writeSSHHostKey(key.publicKey)
            payload.writeBytes(string(Array(blob.readableBytesView)))
            let signatureValue = _RSA.Signing.RSASignature(rawRepresentation: Array(raw.readableBytesView))
            let data = Data(payload.readableBytesView)
            let valid = expected == "rsa-sha2-512"
                ? Self.rsaKey.publicKey.isValidSignature(signatureValue, for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
                : Self.rsaKey.publicKey.isValidSignature(signatureValue, for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
            XCTAssertTrue(valid, expected)
        }
    }

    /// Never SHA-1: a server whose server-sig-algs has no SHA-2 RSA gets no signature at all.
    func testNoSHA1RSASignatures() throws {
        let key = try NIOSSHPrivateKey(rsaKey: Self.rsaKey)
        let offer = NIOSSHUserAuthenticationOffer(username: "u", serviceName: "ssh-connection", offer: .privateKey(.init(privateKey: key)))
        XCTAssertThrowsError(try SSHMessage.UserAuthRequestMessage(request: offer, sessionID: ByteBuffer(), serverSignatureAlgorithms: ["ssh-rsa", "ssh-ed25519"])) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .noCommonRSASignatureAlgorithm)
        }
        // An "ssh-rsa" (SHA-1) signature from a server is not even read.
        var signature = ByteBuffer(bytes: string("ssh-rsa") + string(Array(repeating: 1, count: 256)))
        XCTAssertThrowsError(try signature.readSSHSignature()) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .unknownSignature)
        }
        XCTAssertFalse(NIOSSHPublicKey.knownAlgorithms.contains { $0.elementsEqual("ssh-rsa".utf8) },
                       "an \"ssh-rsa\" user auth request (SHA-1) is never accepted")
    }

    /// Host key signatures over the exchange hash: rsa-sha2-512 made, both SHA-2 kinds checked,
    /// a tampered one refused, and the signature's name must be the negotiated algorithm.
    func testRSAHostKeySignatures() throws {
        let key = try NIOSSHPrivateKey(rsaKey: Self.rsaKey)
        XCTAssertEqual(key.hostKeyAlgorithms, ["rsa-sha2-512"])
        let hash = SHA256.hash(data: Array("exchange hash".utf8))
        let signature = try key.sign(digest: hash)
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: hash))
        XCTAssertFalse(key.publicKey.isValidSignature(signature, for: SHA256.hash(data: Array("other".utf8))))
        XCTAssertTrue(key.publicKey.isRSAKey(usableWith: "rsa-sha2-512", signature: signature))
        XCTAssertFalse(key.publicKey.isRSAKey(usableWith: "rsa-sha2-256", signature: signature))

        var buffer = ByteBuffer()
        buffer.writeSSHSignature(signature)
        var copy = buffer
        XCTAssertEqual(copy.readSSHStringAsString(), "rsa-sha2-512")
        XCTAssertEqual(copy.readSSHString()?.readableBytes, 256)
        let reread = try XCTUnwrap(try buffer.readSSHSignature())
        XCTAssertTrue(key.publicKey.isValidSignature(reread, for: hash))

        // rsa-sha2-256, as a server preferring it signs (made here with _CryptoExtras).
        let sha256 = try Self.rsaKey.signature(for: SHA256.hash(data: Data(hash)), padding: .insecurePKCS1v1_5)
        var other = ByteBuffer(bytes: string("rsa-sha2-256") + string(Array(sha256.rawRepresentation)))
        let parsed = try XCTUnwrap(try other.readSSHSignature())
        XCTAssertTrue(key.publicKey.isValidSignature(parsed, for: hash))
        XCTAssertTrue(key.publicKey.isRSAKey(usableWith: "rsa-sha2-256", signature: parsed))

        // A flipped bit does not.
        var tampered = Array(sha256.rawRepresentation)
        tampered[10] ^= 1
        var bad = ByteBuffer(bytes: string("rsa-sha2-256") + string(tampered))
        XCTAssertFalse(key.publicKey.isValidSignature(try XCTUnwrap(try bad.readSSHSignature()), for: hash))
    }

    func testShortRSAKeysAreRefused() throws {
        let small = try _RSA.Signing.PrivateKey(unsafeKeySize: .init(bitCount: 1024))
        XCTAssertThrowsError(try NIOSSHPrivateKey(rsaKey: small)) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .rsaKeyTooSmall)
        }
        let primitives = try small.publicKey.getKeyPrimitives()
        var wire = ByteBuffer(bytes: string("ssh-rsa") + string([0x01, 0x00, 0x01]) + string([0] + Array(primitives.modulus)))
        XCTAssertThrowsError(try wire.readSSHHostKey()) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .rsaKeyTooSmall)
        }
    }

    /// The client offers RSA host keys last, and asks for EXT_INFO in its first key exchange only.
    func testClientKeyExchangeOffers() throws {
        XCTAssertEqual(SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms.suffix(2), ["rsa-sha2-512", "rsa-sha2-256"])
        XCTAssertEqual(SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms.first, "ssh-ed25519")
        let loop = EmbeddedEventLoop()
        let client = SSHConnectionRole.client(.init(userAuthDelegate: NoAuth(), serverAuthDelegate: AcceptAll()))
        func kexinit(_ previous: ByteBuffer?) -> SSHMessage.KeyExchangeMessage {
            SSHKeyExchangeStateMachine(allocator: ByteBufferAllocator(), loop: loop, role: client, remoteVersion: "SSH-2.0-test",
                                       protectionSchemes: [AES256GCMOpenSSHTransportProtection.self],
                                       previousSessionIdentifier: previous).createKeyExchangeMessage()
        }
        XCTAssertEqual(kexinit(nil).keyExchangeAlgorithms.last, "ext-info-c")
        XCTAssertFalse(kexinit(ByteBuffer(bytes: [1, 2, 3])).keyExchangeAlgorithms.contains("ext-info-c"), "not when rekeying")
        let server = SSHConnectionRole.server(.init(hostKeys: [.init(ed25519Key: .init())], userAuthDelegate: DenyAllServerAuthDelegate()))
        let serverInit = SSHKeyExchangeStateMachine(allocator: ByteBufferAllocator(), loop: loop, role: server, remoteVersion: "SSH-2.0-test",
                                                    protectionSchemes: [AES256GCMOpenSSHTransportProtection.self],
                                                    previousSessionIdentifier: nil).createKeyExchangeMessage()
        XCTAssertFalse(serverInit.keyExchangeAlgorithms.contains("ext-info-c"))
    }

    // MARK: server-sig-algs (RFC 8308)

    func testExtInfoServerSigAlgs() throws {
        let wire: [UInt8] = [7] + uint32(2)
            + string("server-sig-algs") + string("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,rsa-sha2-256")
            + string("publickey-hostbound@openssh.com") + string("0")
        guard case .extInfo(let info)? = try message(wire) else { return XCTFail("not EXT_INFO") }
        XCTAssertEqual(info.serverSignatureAlgorithms, ["ssh-ed25519", "ecdsa-sha2-nistp256", "rsa-sha2-512", "rsa-sha2-256"])
        XCTAssertEqual(bytes(.extInfo(info)), wire, "round trip")
        guard case .extInfo(let none)? = try message([7] + uint32(1) + string("delay-compression") + string("x")) else {
            return XCTFail("not EXT_INFO")
        }
        XCTAssertNil(none.serverSignatureAlgorithms)
    }

    // MARK: keyboard-interactive (RFC 4256)

    /// §3.1: string user, "ssh-connection", "keyboard-interactive", string language, string submethods.
    func testKeyboardInteractiveRequest() throws {
        let offer = NIOSSHUserAuthenticationOffer(username: "tester", serviceName: "ssh-connection", offer: .keyboardInteractive(.init()))
        let request = try SSHMessage.UserAuthRequestMessage(request: offer, sessionID: ByteBuffer())
        let wire = bytes(.userAuthRequest(request))
        XCTAssertEqual(wire, [50] + string("tester") + string("ssh-connection") + string("keyboard-interactive") + string("") + string(""))
        guard case .userAuthRequest(let back)? = try message(wire) else { return XCTFail("not a request") }
        XCTAssertEqual(back.method, .keyboardInteractive(language: "", submethods: ""))
    }

    /// §3.2: string name, string instruction, string language, int num-prompts, then
    /// (string prompt, boolean echo) per prompt. Number 60, shared with PK_OK.
    func testInfoRequestDecodes() throws {
        let wire: [UInt8] = [60] + string("PAM") + string("Answer both.") + string("")
            + uint32(2) + string("Password: ") + [0] + string("Your name: ") + [1]
        guard case .userAuthInfoRequest(let request)? = try message(wire) else { return XCTFail("not an info request") }
        XCTAssertEqual(request.name, "PAM")
        XCTAssertEqual(request.instruction, "Answer both.")
        XCTAssertEqual(request.prompts, [.init(prompt: "Password: ", echo: false), .init(prompt: "Your name: ", echo: true)])
        XCTAssertEqual(bytes(.userAuthInfoRequest(request)), wire, "round trip")

        // What OpenSSH's PAM code sends: empty name and instruction, one no-echo prompt.
        let pam: [UInt8] = [60] + string("") + string("") + string("") + uint32(1) + string("Password:") + [0]
        guard case .userAuthInfoRequest(let simple)? = try message(pam) else { return XCTFail("not an info request") }
        XCTAssertEqual(NIOSSHKeyboardInteractiveChallenge(simple).prompts, [.init(prompt: "Password:", echo: false)])

        // And the empty round PAM often ends with.
        guard case .userAuthInfoRequest(let empty)? = try message([60] + string("") + string("") + string("") + uint32(0)) else {
            return XCTFail("not an info request")
        }
        XCTAssertTrue(empty.prompts.isEmpty)
    }

    /// A real PK_OK still reads as one.
    func testPKOKStillDecodes() throws {
        let key = NIOSSHPrivateKey(ed25519Key: .init())
        let wire = bytes(.userAuthPKOK(.init(key: key.publicKey)))
        guard case .userAuthPKOK(let ok)? = try message(wire) else { return XCTFail("not PK_OK") }
        XCTAssertEqual(ok.key, key.publicKey)
    }

    /// §3.4: int num-responses, then string response per prompt.
    func testInfoResponseEncodes() throws {
        let wire = bytes(.userAuthInfoResponse(.init(responses: ["hunter2", "Ada"])))
        XCTAssertEqual(wire, [61] + uint32(2) + string("hunter2") + string("Ada"))
        guard case .userAuthInfoResponse(let back)? = try message(wire) else { return XCTFail("not a response") }
        XCTAssertEqual(back.responses, ["hunter2", "Ada"])
        XCTAssertEqual(bytes(.userAuthInfoResponse(.init(responses: []))), [61] + uint32(0))
    }

    func testFailureListsKeyboardInteractive() throws {
        guard case .userAuthFailure(let failure)? = try message([51] + string("publickey,keyboard-interactive") + [1]) else {
            return XCTFail("not a failure")
        }
        let methods = NIOSSHAvailableUserAuthenticationMethods(failure)
        XCTAssertTrue(methods.contains(.keyboardInteractive))
        XCTAssertTrue(methods.contains(.publicKey))
        XCTAssertFalse(methods.contains(.password))
        XCTAssertTrue(failure.partialSuccess)
        XCTAssertEqual(NIOSSHAvailableUserAuthenticationMethods.keyboardInteractive.strings, ["keyboard-interactive"])
        XCTAssertFalse(NIOSSHAvailableUserAuthenticationMethods.all.contains(.keyboardInteractive), "`.all` keeps its meaning")
    }
}

private final class NoAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        nextChallengePromise.succeed(nil)
    }
}

private final class AcceptAll: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        validationCompletePromise.succeed(())
    }
}
