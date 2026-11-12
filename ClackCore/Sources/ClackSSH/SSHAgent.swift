import Crypto
import Foundation
import NIOCore
import NIOSSH
import ClackTransport

// SSH agent forwarding (OpenSSH's `ssh -A`), with this client as the agent.
//
// On the session channel the client sends `auth-agent-req@openssh.com`; a server that
// allows it sets SSH_AUTH_SOCK in the session, and every program there that talks to that
// socket (`ssh-add -L`, `git pull`, `ssh otherbox`) gets an `auth-agent@openssh.com`
// channel opened back to this client. On it we answer the SSH agent protocol
// (draft-miller-ssh-agent): list the offered keys, and sign with one when the caller's
// `authorize` says yes. Nothing else: adding, removing or locking keys and extensions all
// get SSH_AGENT_FAILURE. The private keys never leave this process (a Secure Enclave key
// never leaves the enclave); the server only ever sees public keys and signatures.
//
// Every signature waits on `authorize` and on loading the key (which may ask for Face ID),
// both off the event loop, and gives up after `signTimeout`. RSA keys sign only with
// rsa-sha2-256/512: a request for a SHA-1 (`ssh-rsa`) signature is answered with failure.
// A malformed or oversized message closes that one agent channel; the session goes on.

/// One key a forwarded agent offers.
public struct SSHAgentIdentity: Sendable {
    /// The public key in SSH wire format ("string type, ..."), as `ssh-add -L` prints it in base64.
    public let publicKeyBlob: Data
    /// What `ssh-add -L` shows after the key (the key's name in the app).
    public let comment: String
    /// "ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa".
    public let algorithm: String
    /// The caller's own reference for the key (the app's key id), handed back in requests.
    public let id: String?
    let load: @Sendable () async throws -> SSHSigningKey

    /// A key already loaded (signs without asking anyone but `authorize`).
    public init(key: SSHSigningKey, comment: String, id: String? = nil) {
        self.init(publicKeyBlob: key.publicKeyBlob, comment: comment, id: id, load: { key })
    }

    /// A key that is loaded for each signature by `load`, off the event loop: it may ask
    /// for Face ID (a Secure Enclave key set to ask each time) or fail (key gone). The key
    /// it returns must match `publicKeyBlob`, or the signature is refused.
    public init(publicKeyBlob: Data, comment: String, id: String? = nil,
                load: @escaping @Sendable () async throws -> SSHSigningKey) {
        self.publicKeyBlob = publicKeyBlob
        var buffer = ByteBuffer(bytes: publicKeyBlob)
        self.algorithm = buffer.readSSHStringValue() ?? "unknown"
        self.comment = SSHKeyFormat.sanitizedComment(comment) ?? ""
        self.id = id
        self.load = load
    }

    /// "ssh-ed25519 AAAA… comment": one line of `ssh-add -L`.
    public var publicKeyLine: String {
        SSHKeyFormat.publicKeyLine(algorithm: algorithm, blob: publicKeyBlob, comment: comment)
    }

    /// "SHA256:…", as `ssh-add -l` and `ssh-keygen -lf` print it.
    public var fingerprint: String {
        HostKey(algorithm: algorithm, wireBlob: publicKeyBlob).fingerprint
    }

    var isRSA: Bool { algorithm == "ssh-rsa" }
}

/// A signature a program on the server asked the forwarded agent for.
public struct SSHAgentSignRequest: Sendable {
    public let identity: SSHAgentIdentity
    /// What is to be signed.
    public let data: Data
    /// SSH_AGENT_RSA_SHA2_256 (2) / _512 (4), as sent.
    public let flags: UInt32
    /// When `data` is an SSH user-auth request (what `ssh` and `git` over SSH ask an agent
    /// to sign), the user name it signs in as; nil for anything else.
    public let userAuthUser: String?

    public init(identity: SSHAgentIdentity, data: Data, flags: UInt32 = 0, userAuthUser: String? = nil) {
        self.identity = identity
        self.data = data
        self.flags = flags
        self.userAuthUser = userAuthUser
    }
}

/// Why a signature was not made.
public enum SSHAgentRefusal: Sendable, Equatable, CustomStringConvertible {
    /// `authorize` said no (the user denied it, or the policy did).
    case denied
    /// No answer within `signTimeout`.
    case timedOut
    /// An RSA signature with SHA-1 (`ssh-rsa`) was asked for; this agent never makes one.
    case sha1Refused
    /// The key couldn't be loaded (Face ID cancelled, key deleted, wrong passphrase…).
    case keyUnavailable(String)
    case signingFailed(String)

    public var description: String {
        switch self {
        case .denied: return "Denied"
        case .timedOut: return "No answer in time"
        case .sha1Refused: return "The server asked for an SHA-1 RSA signature (ssh-rsa), which Clack never makes"
        case .keyUnavailable(let why): return why
        case .signingFailed(let why): return "Signing failed: \(why)"
        }
    }
}

/// What happened with a forwarded agent, for the UI (each use is shown, never silent).
public enum SSHAgentEvent: Sendable, Equatable {
    /// The server accepted forwarding: SSH_AUTH_SOCK is set in the session.
    case started
    /// The server turned it down (OpenSSH's `AllowAgentForwarding no`). The session goes on.
    case refusedByServer(String)
    /// A program listed the keys (`ssh-add -L`, or `ssh` choosing one).
    case listed(count: Int)
    /// A signature was made with this key.
    case signed(comment: String, fingerprint: String)
    /// A signature was asked for and not made.
    case refused(comment: String, fingerprint: String, reason: SSHAgentRefusal)
}

/// Agent forwarding for one session: what to offer, who decides, who is told.
public struct SSHAgentForwarding: Sendable {
    /// The keys listed to the server, in this order. Only these can be signed with.
    public var identities: [SSHAgentIdentity]
    /// Asked before every signature, off the event loop. Return false to refuse. Should
    /// stop waiting (return false) when its task is cancelled (the timeout passed).
    public var authorize: @Sendable (SSHAgentSignRequest) async -> Bool
    /// Told about starting, listing and every signature made or refused.
    public var onEvent: @Sendable (SSHAgentEvent) -> Void
    /// Longest wait for `authorize` plus loading the key plus signing.
    public var signTimeout: TimeInterval

    public init(identities: [SSHAgentIdentity], signTimeout: TimeInterval = 90,
                authorize: @escaping @Sendable (SSHAgentSignRequest) async -> Bool,
                onEvent: @escaping @Sendable (SSHAgentEvent) -> Void = { _ in }) {
        self.identities = identities
        self.signTimeout = signTimeout
        self.authorize = authorize
        self.onEvent = onEvent
    }
}

/// Whether a session forwards an agent.
public enum SSHAgentForwardingStatus: Sendable, Equatable {
    /// Not asked for.
    case off
    /// The server accepted: programs in the session can use the offered keys.
    case active
    /// Asked for and turned down by the server; the message says so in plain words.
    case refused(String)

    public static let refusedMessage = "The server doesn't allow agent forwarding (AllowAgentForwarding no in its sshd_config), so your keys can't be used from this session. Everything else works as usual."
}

extension SSHSigningKey {
    /// Private key text (OpenSSH, or RSA in PEM / PKCS#8), with its passphrase if it is
    /// encrypted, as a key object: for agent identities, or anything else that signs with
    /// a key the user imported. Throws `SSHKeyFormat.Failure` with the reason.
    public init(openSSH text: String, passphrase: String?) throws {
        do {
            self.init(try PrivateKeyParser.parse(openSSH: text, passphrase: passphrase))
        } catch let failure as PrivateKeyParser.Failure {
            throw SSHKeyFormat.Failure(message: failure.message)
        }
    }

    /// Signs `data` as an SSH agent answers a sign request: the wire-format signature
    /// ("string algorithm, string blob"). RSA keys need `rsaSHA512` set (true: rsa-sha2-512,
    /// false: rsa-sha2-256); SHA-1 is never made.
    func agentSignature(for data: Data, rsaSHA512: Bool) throws -> Data {
        Data(try key.agentSignature(for: data, rsaAlgorithm: rsaSHA512 ? .sha512 : .sha256))
    }
}

// MARK: - The agent protocol (draft-miller-ssh-agent)

enum SSHAgentProtocol {
    static let failure: UInt8 = 5             // SSH_AGENT_FAILURE
    static let success: UInt8 = 6             // SSH_AGENT_SUCCESS
    static let requestIdentities: UInt8 = 11  // SSH_AGENTC_REQUEST_IDENTITIES
    static let identitiesAnswer: UInt8 = 12   // SSH_AGENT_IDENTITIES_ANSWER
    static let signRequest: UInt8 = 13        // SSH_AGENTC_SIGN_REQUEST
    static let signResponse: UInt8 = 14       // SSH_AGENT_SIGN_RESPONSE

    static let rsaSHA256: UInt32 = 2          // SSH_AGENT_RSA_SHA2_256
    static let rsaSHA512: UInt32 = 4          // SSH_AGENT_RSA_SHA2_512

    /// Largest message accepted, as OpenSSH's ssh-agent (AGENT_MAX_LEN): a sign request
    /// carries a session id, a user name and a public key, nowhere near this.
    static let maximumMessageLength = 256 * 1024

    struct Malformed: Error, Equatable {
        let reason: String
    }

    enum Request: Equatable {
        case requestIdentities
        case sign(keyBlob: Data, data: Data, flags: UInt32)
        /// Any other message type (add/remove identities, lock, extensions…): answered with failure.
        case other(UInt8)
    }

    /// One message's contents (after its length), or `Malformed`.
    static func parse(_ payload: [UInt8]) throws -> Request {
        var buffer = ByteBuffer(bytes: payload)
        guard let type = buffer.readInteger(as: UInt8.self) else { throw Malformed(reason: "empty message") }
        switch type {
        case requestIdentities:
            return .requestIdentities
        case signRequest:
            guard let blob = buffer.readSSHBytes(), let data = buffer.readSSHBytes(),
                  let flags = buffer.readInteger(as: UInt32.self) else {
                throw Malformed(reason: "truncated sign request")
            }
            guard buffer.readableBytes == 0 else { throw Malformed(reason: "trailing bytes after a sign request") }
            return .sign(keyBlob: blob, data: data, flags: flags)
        default:
            return .other(type)
        }
    }

    static func identitiesAnswer(_ identities: [(blob: Data, comment: String)]) -> [UInt8] {
        var out = Data([identitiesAnswer])
        out.appendUInt32(UInt32(identities.count))
        for identity in identities {
            out.appendSSHString(identity.blob)
            out.appendSSHString(Data(identity.comment.utf8))
        }
        return [UInt8](out)
    }

    static func signResponse(_ signature: Data) -> [UInt8] {
        var out = Data([signResponse])
        out.appendSSHString(signature)
        return [UInt8](out)
    }

    /// `uint32 length, payload`: one message on the wire.
    static func frame(_ payload: [UInt8]) -> [UInt8] {
        var out = Data()
        out.appendUInt32(UInt32(payload.count))
        out.append(contentsOf: payload)
        return [UInt8](out)
    }

    /// The user name of an SSH user-auth request (RFC 4252 §7: string session id, byte 50,
    /// string user, string service, string "publickey", …), nil if `data` isn't one.
    static func userAuthUser(_ data: Data) -> String? {
        var buffer = ByteBuffer(bytes: data)
        guard buffer.readSSHBuffer() != nil, buffer.readInteger(as: UInt8.self) == 50,
              let user = buffer.readSSHStringValue(), let service = buffer.readSSHStringValue(),
              service == "ssh-connection", let method = buffer.readSSHStringValue(),
              method == "publickey" || method == "publickey-hostbound-v00@openssh.com" else { return nil }
        return user
    }
}

/// Splits a byte stream into agent messages.
struct SSHAgentFramer {
    private var buffer = ByteBuffer()

    mutating func append(_ bytes: ByteBuffer) {
        var bytes = bytes
        buffer.writeBuffer(&bytes)
    }

    /// The next whole message's payload, nil if more bytes are needed. Throws for a zero
    /// or oversized length (the stream can't be trusted after that).
    mutating func next() throws -> [UInt8]? {
        guard let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) else { return nil }
        guard length > 0 else { throw SSHAgentProtocol.Malformed(reason: "zero-length message") }
        guard length <= SSHAgentProtocol.maximumMessageLength else {
            throw SSHAgentProtocol.Malformed(reason: "message of \(length) bytes is over the \(SSHAgentProtocol.maximumMessageLength)-byte limit")
        }
        guard buffer.readableBytes >= 4 + Int(length) else { return nil }
        buffer.moveReaderIndex(forwardBy: 4)
        let payload = buffer.readBytes(length: Int(length)) ?? []
        buffer.discardReadBytes()
        return payload
    }
}

/// Answers one agent message. No NIO: the channel handler feeds it, tests call it directly.
struct SSHAgentResponder: Sendable {
    let forwarding: SSHAgentForwarding

    struct TimedOut: Error {}

    /// The reply to `payload`; throws `Malformed` (the channel should then close).
    func respond(to payload: [UInt8]) async throws -> [UInt8] {
        switch try SSHAgentProtocol.parse(payload) {
        case .requestIdentities:
            forwarding.onEvent(.listed(count: forwarding.identities.count))
            return SSHAgentProtocol.identitiesAnswer(forwarding.identities.map { ($0.publicKeyBlob, $0.comment) })
        case .sign(let blob, let data, let flags):
            guard let identity = forwarding.identities.first(where: { $0.publicKeyBlob == blob }) else {
                return [SSHAgentProtocol.failure]  // not a key we offered
            }
            switch await sign(data, flags: flags, with: identity) {
            case .success(let signature):
                forwarding.onEvent(.signed(comment: identity.comment, fingerprint: identity.fingerprint))
                return SSHAgentProtocol.signResponse(signature)
            case .failure(let reason):
                forwarding.onEvent(.refused(comment: identity.comment, fingerprint: identity.fingerprint, reason: reason))
                return [SSHAgentProtocol.failure]
            }
        case .other:
            return [SSHAgentProtocol.failure]
        }
    }

    fileprivate enum Outcome: Sendable { case success(Data), failure(SSHAgentRefusal) }

    private func sign(_ data: Data, flags: UInt32, with identity: SSHAgentIdentity) async -> Outcome {
        // RSA: SHA-2 only, refused before anyone is asked.
        var rsaSHA512 = true
        if identity.isRSA {
            if flags & SSHAgentProtocol.rsaSHA512 != 0 {
                rsaSHA512 = true
            } else if flags & SSHAgentProtocol.rsaSHA256 != 0 {
                rsaSHA512 = false
            } else {
                return .failure(.sha1Refused)
            }
        }
        let request = SSHAgentSignRequest(identity: identity, data: data, flags: flags,
                                          userAuthUser: SSHAgentProtocol.userAuthUser(data))
        let forwarding = self.forwarding
        let useSHA512 = rsaSHA512
        do {
            return try await Self.withTimeout(forwarding.signTimeout) {
                guard await forwarding.authorize(request), !Task.isCancelled else { return .failure(.denied) }
                let key: SSHSigningKey
                do { key = try await identity.load() } catch is CancellationError {
                    throw TimedOut()
                } catch {
                    return .failure(.keyUnavailable(Self.describe(error)))
                }
                guard key.publicKeyBlob == identity.publicKeyBlob else {
                    return .failure(.keyUnavailable("The key changed since it was offered."))
                }
                try Task.checkCancellation()
                do {
                    return .success(try key.agentSignature(for: data, rsaSHA512: useSHA512))
                } catch {
                    return .failure(.signingFailed(Self.describe(error)))
                }
            }
        } catch {
            return .failure(.timedOut)
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    /// Runs `body`, or throws `TimedOut` after `seconds` (cancelling it).
    private static func withTimeout(_ seconds: TimeInterval,
                                    _ body: @escaping @Sendable () async throws -> Outcome) async throws -> Outcome {
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }
}

// MARK: - Channels

/// Lives on one `auth-agent@openssh.com` channel: reads framed messages, answers them one
/// at a time and in order (the protocol is request, reply), off the event loop. A
/// malformed or oversized message, or too many queued, closes this channel only.
final class SSHAgentChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    /// Requests waiting behind the one being answered; a client that piles up more than
    /// this without reading replies is not a real one.
    static let maximumQueued = 16

    private let responder: SSHAgentResponder
    private var framer = SSHAgentFramer()
    private var queue: [[UInt8]] = []
    private var busy = false
    private var closed = false
    private var inputClosed = false
    private var current: Task<Void, Never>?
    private var channel: Channel?

    init(responder: SSHAgentResponder) {
        self.responder = responder
    }

    func handlerAdded(context: ChannelHandlerContext) {
        channel = context.channel
        // Keep the channel after the program's EOF, so a reply still in progress goes out.
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard !closed, message.type == .channel, case .byteBuffer(let bytes) = message.data else { return }
        framer.append(bytes)
        do {
            while let payload = try framer.next() {
                guard queue.count < Self.maximumQueued else {
                    throw SSHAgentProtocol.Malformed(reason: "too many requests queued")
                }
                queue.append(payload)
            }
        } catch {
            shut(context.channel)
            return
        }
        pump()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            inputClosed = true
            if !busy && queue.isEmpty { shut(context.channel) }
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        shut(context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        stop()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        stop()
    }

    private func pump() {
        guard !busy, !closed, let channel, !queue.isEmpty else { return }
        let payload = queue.removeFirst()
        busy = true
        let responder = self.responder
        let loop = channel.eventLoop
        current = Task { [self] in
            let reply: [UInt8]?
            do { reply = try await responder.respond(to: payload) } catch { reply = nil }
            loop.execute { self.finish(reply) }
        }
    }

    private func finish(_ reply: [UInt8]?) {
        busy = false
        current = nil
        guard !closed, let channel else { return }
        guard let reply else { return shut(channel) }  // malformed
        let bytes = ByteBuffer(bytes: SSHAgentProtocol.frame(reply))
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(bytes)), promise: nil)
        if queue.isEmpty && inputClosed {
            shut(channel)
        } else {
            pump()
        }
    }

    private func shut(_ channel: Channel) {
        stop()
        channel.close(promise: nil)
    }

    private func stop() {
        closed = true
        queue.removeAll()
        current?.cancel()
        current = nil
    }
}

/// Decides what to do with channels the server opens on a connection: an agent channel
/// is answered while forwarding is on for it; anything else (and an agent channel when
/// it isn't) is refused, so the server never gets a channel nobody reads.
final class InboundChannels: @unchecked Sendable {
    private let lock = NSLock()
    private var responder: SSHAgentResponder?

    var agent: SSHAgentForwarding? {
        get { lock.withLock { responder?.forwarding } }
        set { lock.withLock { responder = newValue.map(SSHAgentResponder.init(forwarding:)) } }
    }

    func initialize(_ child: Channel, type: SSHChannelType) -> EventLoopFuture<Void> {
        guard case .agentForwarding = type, let responder = lock.withLock({ responder }) else {
            return child.eventLoop.makeFailedFuture(ChannelError.operationUnsupported)
        }
        return child.eventLoop.makeCompletedFuture {
            try child.pipeline.syncOperations.addHandler(SSHAgentChannelHandler(responder: responder))
        }
    }
}

extension SSHConnection {
    /// Asks for agent forwarding on `session` (before its shell or command starts, so
    /// SSH_AUTH_SOCK is in their environment). Agent channels are answered from now on;
    /// the future says whether the server agreed (if not, they are refused again).
    func requestAgentForwarding(_ agent: SSHAgentForwarding, on session: Channel,
                                handler: SessionHandler) -> EventLoopFuture<Bool> {
        inbound.agent = agent
        let inbound = self.inbound
        return handler.request(SSHChannelRequestEvent.AgentForwardingRequest(wantReply: true), on: session)
            .map { accepted in
                if !accepted { inbound.agent = nil }
                return accepted
            }
    }

    /// The status once the server answered (or the session closed first), told to the agent.
    static func agentStatus(_ reply: EventLoopFuture<Bool>?, agent: SSHAgentForwarding?) async -> SSHAgentForwardingStatus {
        guard let reply, let agent else { return .off }
        let accepted = (try? await reply.get()) ?? false
        if accepted {
            agent.onEvent(.started)
            return .active
        }
        agent.onEvent(.refusedByServer(SSHAgentForwardingStatus.refusedMessage))
        return .refused(SSHAgentForwardingStatus.refusedMessage)
    }
}
