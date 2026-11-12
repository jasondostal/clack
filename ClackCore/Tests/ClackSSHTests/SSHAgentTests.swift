import Crypto
import _CryptoExtras
import Foundation
import NIOCore
import NIOEmbedded
import NIOSSH
import XCTest
import ClackTransport
@testable import ClackSSH

/// The agent side of SSH agent forwarding (draft-miller-ssh-agent), without a server:
/// framing, every message this agent answers, the bytes laid out by hand, signatures
/// checked with CryptoKit against the public key (not by the code that made them).
final class SSHAgentTests: XCTestCase {
    // MARK: Byte helpers

    private func string(_ bytes: [UInt8]) -> [UInt8] { uint32(UInt32(bytes.count)) + bytes }
    private func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }
    private func string(_ data: Data) -> [UInt8] { string([UInt8](data)) }

    private func uint32(_ n: UInt32) -> [UInt8] {
        [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
    }

    private func signRequest(_ blob: Data, data: [UInt8], flags: UInt32) -> [UInt8] {
        [13] + string(blob) + string(data) + uint32(flags)
    }

    /// An SSH user-auth request as `ssh` asks an agent to sign it (RFC 4252 §7).
    private func userAuthPayload(user: String, key: SSHAgentIdentity) -> [UInt8] {
        string(Array(repeating: 9, count: 32)) + [50] + string(user) + string("ssh-connection") + string("publickey")
            + [1] + string(key.algorithm) + string(key.publicKeyBlob)
    }

    private func forwarding(_ identities: [SSHAgentIdentity], timeout: TimeInterval = 5,
                            events: Box<SSHAgentEvent>? = nil,
                            requests: Box<SSHAgentSignRequest>? = nil,
                            allow: Bool = true) -> SSHAgentResponder {
        SSHAgentResponder(forwarding: SSHAgentForwarding(
            identities: identities, signTimeout: timeout,
            authorize: { request in requests?.append(request); return allow },
            onEvent: { events?.append($0) }))
    }

    private static let ed25519 = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
    private static let p256 = SSHSigningKey(p256: P256.Signing.PrivateKey())
    private static let rsaPrivate = try! _RSA.Signing.PrivateKey(keySize: .bits2048)
    private static let rsa = SSHSigningKey(try! NIOSSHPrivateKey(rsaKey: rsaPrivate))

    // MARK: Framing

    func testFramerSplitsMessagesAndWaitsForWholeOnes() throws {
        var framer = SSHAgentFramer()
        let wire = SSHAgentProtocol.frame([11]) + SSHAgentProtocol.frame([13, 1, 2, 3])
        XCTAssertEqual(wire, [0, 0, 0, 1, 11, 0, 0, 0, 4, 13, 1, 2, 3])
        var got: [[UInt8]] = []
        for byte in wire {
            framer.append(ByteBuffer(bytes: [byte]))
            while let payload = try framer.next() { got.append(payload) }
        }
        XCTAssertEqual(got, [[11], [13, 1, 2, 3]])
        XCTAssertNil(try framer.next())
    }

    func testFramerRefusesZeroLengthAndOversizedMessages() {
        var zero = SSHAgentFramer()
        zero.append(ByteBuffer(bytes: [0, 0, 0, 0]))
        XCTAssertThrowsError(try zero.next())

        var huge = SSHAgentFramer()
        huge.append(ByteBuffer(bytes: uint32(UInt32(SSHAgentProtocol.maximumMessageLength + 1))))
        XCTAssertThrowsError(try huge.next(), "refused from the length alone, before the bytes arrive")

        var limit = SSHAgentFramer()
        limit.append(ByteBuffer(bytes: uint32(UInt32(SSHAgentProtocol.maximumMessageLength))))
        XCTAssertNil(try limit.next(), "the largest allowed message just waits for its bytes")
    }

    func testMalformedMessagesThrow() async {
        let responder = forwarding([SSHAgentIdentity(key: Self.ed25519, comment: "k")])
        for bad: [UInt8] in [
            [],                                              // no type
            [13],                                            // sign request, no key
            [13] + string("key"),                            // no data
            [13] + string("key") + string("data") + [0, 0],  // flags cut short
            [13] + string("key") + string("data") + uint32(0) + [7],  // trailing byte
            [13, 0, 0, 0, 9, 1],                             // string longer than the message
        ] {
            do {
                _ = try await responder.respond(to: bad)
                XCTFail("\(bad) should be malformed")
            } catch {
                XCTAssertTrue(error is SSHAgentProtocol.Malformed, "\(error)")
            }
        }
    }

    // MARK: Identities

    /// SSH_AGENT_IDENTITIES_ANSWER: byte 12, uint32 count, then string key blob, string
    /// comment per key; each identity prints as the `ssh-add -L` line of its key.
    func testIdentitiesAnswerForEachKeyType() async throws {
        let ed = try Tools.generateKey(type: "ed25519")
        let ecdsa = try Tools.generateKey(type: "ecdsa", bits: 256)
        let rsa = try Tools.generateKey(type: "rsa", bits: 3072)
        var identities: [SSHAgentIdentity] = []
        for generated in [ed, ecdsa, rsa] {
            let key = try SSHSigningKey(openSSH: generated.privateKey, passphrase: nil)
            identities.append(SSHAgentIdentity(key: key, comment: "clack-test"))
            // ssh-keygen's .pub line is exactly what `ssh-add -L` prints for the key.
            XCTAssertEqual(identities.last!.publicKeyLine, generated.publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        identities.append(SSHAgentIdentity(key: Self.p256, comment: "phone key"))
        XCTAssertEqual(identities.map(\.algorithm), ["ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa", "ecdsa-sha2-nistp256"])

        let events = Box<SSHAgentEvent>()
        let reply = try await forwarding(identities, events: events).respond(to: [11])
        var expected: [UInt8] = [12] + uint32(4)
        for identity in identities { expected += string(identity.publicKeyBlob) + string(identity.comment) }
        XCTAssertEqual(reply, expected)
        XCTAssertEqual(events.values, [.listed(count: 4)])

        // Fingerprints as ssh-keygen -lf prints them.
        XCTAssertEqual(identities[0].fingerprint, try Tools.keygenFingerprint(ofPublicKeyLine: ed.publicKey))
    }

    func testNoIdentitiesIsAnEmptyAnswer() async throws {
        let reply = try await forwarding([]).respond(to: [11])
        XCTAssertEqual(reply, [12, 0, 0, 0, 0])
    }

    func testCommentsCannotCarryControlCharacters() {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "laptop\nkey\u{7}")
        XCTAssertEqual(identity.comment, "laptop key")
    }

    // MARK: Signatures

    /// SSH_AGENT_SIGN_RESPONSE: byte 14, string signature (string algorithm, string blob).
    private func signature(of reply: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws -> (String, [UInt8]) {
        var buffer = ByteBuffer(bytes: reply)
        XCTAssertEqual(buffer.readInteger(as: UInt8.self), 14, "a sign response", file: file, line: line)
        var signature = try XCTUnwrap(buffer.readSSHBuffer(), file: file, line: line)
        XCTAssertEqual(buffer.readableBytes, 0, file: file, line: line)
        let algorithm = try XCTUnwrap(signature.readSSHStringValue(), file: file, line: line)
        let blob = try XCTUnwrap(signature.readSSHBytes(), file: file, line: line)
        XCTAssertEqual(signature.readableBytes, 0, file: file, line: line)
        return (algorithm, [UInt8](blob))
    }

    func testEd25519SignatureVerifies() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        let data = userAuthPayload(user: "git", key: identity)
        let reply = try await forwarding([identity]).respond(to: signRequest(identity.publicKeyBlob, data: data, flags: 0))
        let (algorithm, blob) = try signature(of: reply)
        XCTAssertEqual(algorithm, "ssh-ed25519")
        var keyBlob = ByteBuffer(bytes: identity.publicKeyBlob)
        _ = keyBlob.readSSHStringValue()
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: try XCTUnwrap(keyBlob.readSSHBytes()))
        XCTAssertTrue(publicKey.isValidSignature(blob, for: data))
        XCTAssertFalse(publicKey.isValidSignature(blob, for: data + [0]))
    }

    /// ECDSA: the blob is string(mpint r, mpint s) over SHA-256 of the data (RFC 5656 §3.1.2).
    func testP256SignatureVerifies() async throws {
        let identity = SSHAgentIdentity(key: Self.p256, comment: "p256")
        let data = userAuthPayload(user: "deploy", key: identity)
        let reply = try await forwarding([identity]).respond(to: signRequest(identity.publicKeyBlob, data: data, flags: 0))
        let (algorithm, blob) = try signature(of: reply)
        XCTAssertEqual(algorithm, "ecdsa-sha2-nistp256")
        var rs = ByteBuffer(bytes: blob)
        func scalar(_ bytes: Data?) throws -> [UInt8] {
            let magnitude = [UInt8](try XCTUnwrap(bytes)).drop(while: { $0 == 0 })
            return [UInt8](repeating: 0, count: 32 - magnitude.count) + magnitude
        }
        let r = try scalar(rs.readSSHBytes()), s = try scalar(rs.readSSHBytes())
        let ecdsa = try P256.Signing.ECDSASignature(rawRepresentation: r + s)
        var keyBlob = ByteBuffer(bytes: identity.publicKeyBlob)
        _ = keyBlob.readSSHStringValue(); _ = keyBlob.readSSHStringValue()
        let publicKey = try P256.Signing.PublicKey(x963Representation: try XCTUnwrap(keyBlob.readSSHBytes()))
        XCTAssertTrue(publicKey.isValidSignature(ecdsa, for: data))
        XCTAssertFalse(publicKey.isValidSignature(ecdsa, for: data + [0]))
    }

    /// RSA: SSH_AGENT_RSA_SHA2_256 (2) → rsa-sha2-256, SSH_AGENT_RSA_SHA2_512 (4) or both →
    /// rsa-sha2-512; PKCS#1 v1.5 over the data, as long as the modulus (RFC 8332).
    func testRSAFlagsPickTheSHA2Algorithm() async throws {
        let identity = SSHAgentIdentity(key: Self.rsa, comment: "rsa")
        let data = userAuthPayload(user: "git", key: identity)
        let publicKey = Self.rsaPrivate.publicKey
        for (flags, expected) in [(UInt32(2), "rsa-sha2-256"), (4, "rsa-sha2-512"), (6, "rsa-sha2-512")] {
            let reply = try await forwarding([identity]).respond(to: signRequest(identity.publicKeyBlob, data: data, flags: flags))
            let (algorithm, blob) = try signature(of: reply)
            XCTAssertEqual(algorithm, expected, "flags \(flags)")
            XCTAssertEqual(blob.count, 256)
            let signature = _RSA.Signing.RSASignature(rawRepresentation: blob)
            let valid = expected == "rsa-sha2-256"
                ? publicKey.isValidSignature(signature, for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
                : publicKey.isValidSignature(signature, for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
            XCTAssertTrue(valid, "flags \(flags)")
        }
    }

    /// No SHA-2 flag means an `ssh-rsa` (SHA-1) signature: refused, and nobody is asked.
    func testRSAWithoutSHA2FlagsIsRefusedWithoutAsking() async throws {
        let identity = SSHAgentIdentity(key: Self.rsa, comment: "rsa")
        let events = Box<SSHAgentEvent>(), requests = Box<SSHAgentSignRequest>()
        let responder = forwarding([identity], events: events, requests: requests)
        for flags: UInt32 in [0, 1, 8] {
            let reply = try await responder.respond(to: signRequest(identity.publicKeyBlob, data: [1, 2, 3], flags: flags))
            XCTAssertEqual(reply, [5], "flags \(flags)")
        }
        XCTAssertTrue(requests.values.isEmpty)
        XCTAssertEqual(events.values.last, .refused(comment: "rsa", fingerprint: identity.fingerprint, reason: .sha1Refused))
    }

    /// Flags don't matter to the other key types.
    func testFlagsAreIgnoredForOtherKeys() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        let reply = try await forwarding([identity]).respond(to: signRequest(identity.publicKeyBlob, data: [1], flags: 6))
        XCTAssertEqual(try signature(of: reply).0, "ssh-ed25519")
    }

    func testTheRequestNamesTheKeyAndTheUser() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "laptop key", id: "key-1")
        let requests = Box<SSHAgentSignRequest>(), events = Box<SSHAgentEvent>()
        let data = userAuthPayload(user: "git", key: identity)
        _ = try await forwarding([identity], events: events, requests: requests)
            .respond(to: signRequest(identity.publicKeyBlob, data: data, flags: 0))
        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.identity.id, "key-1")
        XCTAssertEqual(request.userAuthUser, "git")
        XCTAssertEqual(request.data, Data(data))
        XCTAssertEqual(events.values, [.signed(comment: "laptop key", fingerprint: identity.fingerprint)])
        XCTAssertNil(SSHAgentProtocol.userAuthUser(Data([1, 2, 3])), "arbitrary data names no user")
    }

    // MARK: Refusals

    func testDeniedSignatureIsAFailure() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        let events = Box<SSHAgentEvent>()
        let reply = try await forwarding([identity], events: events, allow: false)
            .respond(to: signRequest(identity.publicKeyBlob, data: [1], flags: 0))
        XCTAssertEqual(reply, [5])
        XCTAssertEqual(events.values, [.refused(comment: "ed", fingerprint: identity.fingerprint, reason: .denied)])
    }

    func testAKeyThatWasNotOfferedCannotSign() async throws {
        let offered = SSHAgentIdentity(key: Self.ed25519, comment: "offered")
        let requests = Box<SSHAgentSignRequest>()
        let reply = try await forwarding([offered], requests: requests)
            .respond(to: signRequest(Self.p256.publicKeyBlob, data: [1], flags: 0))
        XCTAssertEqual(reply, [5])
        XCTAssertTrue(requests.values.isEmpty)
    }

    func testNoAnswerInTimeIsAFailure() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        let events = Box<SSHAgentEvent>()
        let responder = SSHAgentResponder(forwarding: SSHAgentForwarding(
            identities: [identity], signTimeout: 0.2,
            authorize: { _ in
                // A prompt nobody answers: waits until cancelled.
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
                return false
            },
            onEvent: { events.append($0) }))
        let started = Date()
        let reply = try await responder.respond(to: signRequest(identity.publicKeyBlob, data: [1], flags: 0))
        XCTAssertEqual(reply, [5])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(events.values, [.refused(comment: "ed", fingerprint: identity.fingerprint, reason: .timedOut)])
    }

    func testAKeyThatFailsToLoadIsAFailure() async throws {
        struct FaceIDCancelled: LocalizedError { var errorDescription: String? { "Face ID was cancelled." } }
        let events = Box<SSHAgentEvent>()
        let failing = SSHAgentIdentity(publicKeyBlob: Self.p256.publicKeyBlob, comment: "enclave") { throw FaceIDCancelled() }
        let swapped = SSHAgentIdentity(publicKeyBlob: Self.ed25519.publicKeyBlob, comment: "swapped") { Self.p256 }
        let responder = forwarding([failing, swapped], events: events)
        let first = try await responder.respond(to: signRequest(failing.publicKeyBlob, data: [1], flags: 0))
        let second = try await responder.respond(to: signRequest(swapped.publicKeyBlob, data: [1], flags: 0))
        XCTAssertEqual(first, [5])
        XCTAssertEqual(second, [5])
        XCTAssertEqual(events.values, [
            .refused(comment: "enclave", fingerprint: failing.fingerprint, reason: .keyUnavailable("Face ID was cancelled.")),
            .refused(comment: "swapped", fingerprint: swapped.fingerprint,
                     reason: .keyUnavailable("The key changed since it was offered.")),
        ])
    }

    /// Loaded per signature: a key that asks for Face ID each time is loaded each time.
    func testLoaderRunsForEverySignature() async throws {
        let loads = Counter()
        let identity = SSHAgentIdentity(publicKeyBlob: Self.p256.publicKeyBlob, comment: "enclave") {
            loads.increment()
            return Self.p256
        }
        let responder = forwarding([identity])
        for _ in 0..<3 {
            _ = try await responder.respond(to: signRequest(identity.publicKeyBlob, data: [1], flags: 0))
        }
        XCTAssertEqual(loads.count, 3)
    }

    /// Adding, removing, locking, extensions (session-bind@openssh.com included) and the
    /// old protocol 1 messages: SSH_AGENT_FAILURE, never success.
    func testEverythingElseIsAFailure() async throws {
        let responder = forwarding([SSHAgentIdentity(key: Self.ed25519, comment: "ed")])
        let others: [[UInt8]] = [
            [17] + string("ssh-ed25519") + string([1]) + string([2]) + string("c"),  // ADD_IDENTITY
            [25] + string("ssh-ed25519"),                                          // ADD_ID_CONSTRAINED
            [18] + string(Self.ed25519.publicKeyBlob),                             // REMOVE_IDENTITY
            [19],                                                                  // REMOVE_ALL_IDENTITIES
            [20], [21],                                                            // smartcard add/remove
            [22] + string("passphrase"), [23] + string("passphrase"),              // LOCK, UNLOCK
            [27] + string("session-bind@openssh.com") + string([1]),               // EXTENSION
            [27] + string("query"),
            [1], [9], [200],
        ]
        for message in others {
            let reply = try await responder.respond(to: message)
            XCTAssertEqual(reply, [5], "type \(message[0])")
        }
    }

    // MARK: The channel handler

    private final class Outbound: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = SSHChannelData
        let bytes = Box<UInt8>()
        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            if case .byteBuffer(let buffer) = unwrapOutboundIn(data).data { buffer.readableBytesView.forEach(bytes.append) }
            promise?.succeed(())
        }
    }

    private func pipeline(_ responder: SSHAgentResponder) throws -> (EmbeddedChannel, Outbound) {
        let outbound = Outbound()
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.addHandler(outbound)
        try channel.pipeline.syncOperations.addHandler(SSHAgentChannelHandler(responder: responder))
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()  // active, as a child channel is
        XCTAssertTrue(channel.isActive)
        return (channel, outbound)
    }

    private func send(_ bytes: [UInt8], to channel: EmbeddedChannel) throws {
        try channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes))))
    }

    private func waitFor(_ count: Int, _ outbound: Outbound, on channel: EmbeddedChannel) async throws {
        for _ in 0..<200 where outbound.bytes.values.count < count {
            try await Task.sleep(nanoseconds: 10_000_000)
            channel.embeddedEventLoop.run()
        }
    }

    /// Two requests in one write are answered in order, each as a framed reply.
    func testChannelAnswersPipelinedRequestsInOrder() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        let (channel, outbound) = try pipeline(forwarding([identity]))
        try send(SSHAgentProtocol.frame([11]) + SSHAgentProtocol.frame([19]), to: channel)
        let identities = SSHAgentProtocol.frame(SSHAgentProtocol.identitiesAnswer([(identity.publicKeyBlob, "ed")]))
        let expected = identities + SSHAgentProtocol.frame([5])
        try await waitFor(expected.count, outbound, on: channel)
        XCTAssertEqual(outbound.bytes.values, expected)
        XCTAssertTrue(channel.isActive)
        _ = try? channel.finish()
    }

    /// Malformed input closes this agent channel (and only it).
    func testChannelClosesOnMalformedOrOversizedInput() async throws {
        let identity = SSHAgentIdentity(key: Self.ed25519, comment: "ed")
        for bad in [SSHAgentProtocol.frame([13, 0, 0]), uint32(1 << 20), uint32(0)] {
            let (channel, outbound) = try pipeline(forwarding([identity]))
            try send(bad, to: channel)
            for _ in 0..<100 where channel.isActive {
                try await Task.sleep(nanoseconds: 10_000_000)
                channel.embeddedEventLoop.run()
            }
            XCTAssertFalse(channel.isActive, "\(bad)")
            XCTAssertTrue(outbound.bytes.values.isEmpty, "no reply to \(bad)")
        }
    }

    // MARK: Inbound channels

    func testOnlyAgentChannelsAreAcceptedAndOnlyWhileForwarding() throws {
        let inbound = InboundChannels()
        let loop = EmbeddedEventLoop()
        defer { try? loop.syncShutdownGracefully() }
        let session = EmbeddedChannel(loop: loop)
        XCTAssertThrowsError(try inbound.initialize(session, type: .agentForwarding).wait(), "not asked for yet")
        inbound.agent = SSHAgentForwarding(identities: [], authorize: { _ in false })
        XCTAssertNoThrow(try inbound.initialize(EmbeddedChannel(loop: loop), type: .agentForwarding).wait())
        XCTAssertThrowsError(try inbound.initialize(EmbeddedChannel(loop: loop), type: .session).wait())
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 1)
        XCTAssertThrowsError(try inbound.initialize(
            EmbeddedChannel(loop: loop),
            type: .forwardedTCPIP(.init(listeningHost: "localhost", listeningPort: 80, originatorAddress: address))).wait())
        inbound.agent = nil
        XCTAssertThrowsError(try inbound.initialize(EmbeddedChannel(loop: loop), type: .agentForwarding).wait())
    }

    // MARK: Keys from text

    func testSigningKeyFromKeyText() throws {
        let generated = SSHKeyFormat.generateEd25519(comment: "made here")
        let key = try SSHSigningKey(openSSH: generated.privateKeyOpenSSH, passphrase: nil)
        XCTAssertEqual(key.publicKeyLine(comment: "made here"), generated.publicKeyLine)
        XCTAssertThrowsError(try SSHSigningKey(openSSH: "not a key", passphrase: nil)) { error in
            XCTAssertTrue(error is SSHKeyFormat.Failure)
        }
    }
}
