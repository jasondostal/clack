import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// An authenticated SSH connection used to reach other servers (OpenSSH's ProxyJump):
/// each connection made through it runs inside a `direct-tcpip` channel it opens to
/// that server's address and port, with its own key exchange, host key check and
/// sign-in end to end (the jump host only sees encrypted bytes).
///
/// Lifetime: whoever connects holds it; every connection made through it holds it too,
/// until that connection closes. It closes when the last hold is released, so it stays
/// up exactly as long as something uses it. Keepalives run on it as on any connection.
/// If it drops, every connection riding on it ends with
/// `TransportError.connectionLost("Lost the connection to the jump host NAME ...")`.
///
/// Chains: connect a jump host through another one (`options.jumpHost`, or
/// `SSHJumpHost.current`). Each hop holds the one before it.
public final class SSHJumpHost: @unchecked Sendable {
    /// The jump host connections in this task go through when their `SSHOptions` name
    /// none: the app sets it around a sign-in so every kind of connection (terminal,
    /// mosh's bootstrap, SFTP) takes the same route without new parameters.
    @TaskLocal public static var current: SSHJumpHost?

    /// The host's display name, for messages.
    public let name: String
    /// user@host[:port], for messages.
    public let endpoint: String
    let connection: SSHConnection
    let dependents: JumpDependents
    private let lock = NSLock()
    private var holds = 1

    private init(name: String, endpoint: String, connection: SSHConnection) {
        self.name = name
        self.endpoint = endpoint
        self.connection = connection
        self.dependents = connection.dependents
    }

    /// Connects and signs in to `host` as a jump host. `options.jumpHost` (or
    /// `SSHJumpHost.current`) is the hop before it, if any. Failures name this hop
    /// (`SSHJumpError`); the user cancelling a prompt and task cancellation pass through.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: SSHOptions = SSHOptions(environment: [:])
    ) async throws -> SSHJumpHost {
        let endpoint = SSHJumpError.endpoint(host)
        do {
            let connection = try await SSHConnection.establish(
                host: host, credential: credential, knownHostKey: knownHostKey,
                validateHostKey: validateHostKey, options: options, hooks: ConnectHooks()
            )
            let jump = SSHJumpHost(name: host.displayName, endpoint: endpoint, connection: connection)
            connection.dependents.name = host.displayName
            return jump
        } catch let error as TransportError {
            if case .connectFailed("Cancelled.") = error { throw error }
            throw SSHJumpError(hop: host.displayName, endpoint: endpoint, error: error)
        }
    }

    /// True until the connection is gone.
    public var isOpen: Bool { connection.channel.isActive }

    /// Drops the caller's hold. The connection closes once nothing holds it.
    /// Call exactly once per `connect`.
    public func release() {
        let close: Bool = lock.withLock {
            guard holds > 0 else { return false }
            holds -= 1
            return holds == 0
        }
        if close {
            dependents.closingDeliberately()
            connection.close()
        }
    }

    /// Closes the connection now, whatever holds it (the sessions on it end with the
    /// jump host's loss). For tests and for tearing a whole route down.
    public func close() {
        connection.close()
    }

    /// Waits until the connection is closed.
    public func waitUntilClosed() async {
        try? await connection.channel.closeFuture.get()
    }

    /// Adds a hold; false if the connection already went (nothing to ride on).
    func hold() -> Bool {
        lock.withLock {
            guard holds > 0, connection.channel.isActive else { return false }
            holds += 1
            return true
        }
    }

    /// Opens a `direct-tcpip` channel to `host`:`port` and runs `initialize` on it (on
    /// its event loop) before it is active, so an SSH handler added there starts its
    /// handshake as soon as the server's side is connected. The channel holds this jump
    /// host until it closes, and is told about the jump host's loss through `failures`.
    func openTunnel(to host: String, port: Int, failures: FirstError,
                    initialize: @escaping @Sendable (Channel) throws -> Void) async throws -> Channel {
        guard hold() else {
            throw TransportError.connectionLost(JumpDependents.lostMessage(name: name, reason: "it had already closed"))
        }
        let parent = connection.channel
        let dependents = self.dependents
        let promise = parent.eventLoop.makePromise(of: Channel.self)
        let originator = (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))!
        let type = SSHChannelType.directTCPIP(.init(targetHost: host, targetPort: port, originatorAddress: originator))
        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: type) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        dependents.add(failures)
                        try child.pipeline.syncOperations.addHandler(SSHChannelDataCodec())
                        try initialize(child)
                    }
                }
            } catch {
                promise.fail(error)
            }
        }
        do {
            let channel = try await promise.futureResult.get()
            channel.closeFuture.whenComplete { [self] _ in
                dependents.remove(failures)
                release()
            }
            return channel
        } catch {
            dependents.remove(failures)
            release()
            throw TransportError.connectFailed(Self.tunnelFailure(error, jump: name, host: host, port: port))
        }
    }

    /// Why the jump host would not open a channel to host:port, in words.
    static func tunnelFailure(_ error: Error, jump: String, host: String, port: Int) -> String {
        let target = port == 22 ? host : (host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)")
        let prefix = "The jump host \(jump) could not reach \(target)"
        if let refusal = ChannelOpenRefusal(error) {
            return prefix + ": " + refusal.explanation + "."
        }
        if let ssh = error as? NIOSSHError, ssh.type == .creatingChannelAfterClosure || ssh.type == .tcpShutdown {
            return prefix + ": the connection to \(jump) closed."
        }
        return prefix + " (\(ErrorText.describe(error)))."
    }
}

/// A server's refusal to open a channel (SSH_MSG_CHANNEL_OPEN_FAILURE, RFC 4254 §5.1).
/// swift-nio-ssh carries the reason code and text only in its error's description.
struct ChannelOpenRefusal: Equatable {
    var code: UInt32
    var text: String

    init(code: UInt32, text: String) {
        self.code = code
        self.text = text
    }

    init?(_ error: Error) {
        guard let ssh = error as? NIOSSHError, ssh.type == .channelSetupRejected else { return nil }
        // "NIOSSHError.channelSetupRejected: Reason: 2 open failed"
        let description = String(describing: ssh)
        guard let range = description.range(of: "Reason: ") else { return nil }
        let rest = description[range.upperBound...]
        let number = rest.prefix { $0.isNumber }
        guard let code = UInt32(number) else { return nil }
        self.init(code: code, text: rest.dropFirst(number.count).trimmingCharacters(in: .whitespaces))
    }

    /// For the person reading the error.
    var explanation: String {
        let detail = text.isEmpty || text == "open failed" ? "" : " (\(text))"
        switch code {
        case 1: return "the server does not allow forwarding (AllowTcpForwarding or PermitOpen in its sshd_config)" + detail
        case 2: return "the server could not connect there" + detail
        case 3: return "the server does not support forwarding" + detail
        case 4: return "the server is out of resources" + detail
        default: return "the server refused (code \(code))" + detail
        }
    }
}

/// A jump host connection (one hop of a route) failed. Names the hop; `error` is what
/// went wrong there. A wrong password or passphrase on a hop is still recognisable as
/// one (`error` is `.authFailed` with the server's words).
public struct SSHJumpError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    public var hop: String
    public var endpoint: String
    public var error: TransportError

    public init(hop: String, endpoint: String, error: TransportError) {
        self.hop = hop
        self.endpoint = endpoint
        self.error = error
    }

    public var description: String {
        let what: String
        switch error {
        case .closed: what = "the connection is closed."
        case .connectFailed(let reason): what = "could not connect: \(reason)"
        case .connectionLost(let reason): what = "the connection was lost: \(reason)"
        case .authFailed(let reason): what = "sign-in failed: \(reason)"
        case .hostKeyMismatch(let expected, let got):
            what = "its host key changed, so the connection was not made.\nTrusted: \(expected)\nPresented: \(got)"
        case .hostKeyRejected: what = "its host key was not trusted, so the connection was not made."
        }
        return "Jump host \(hop) (\(endpoint)): " + what
    }

    public var errorDescription: String? { description }

    static func endpoint(_ host: HostProfile) -> String {
        let address = host.port == 22 ? host.hostname
            : host.hostname.contains(":") ? "[\(host.hostname)]:\(host.port)" : "\(host.hostname):\(host.port)"
        return host.username.isEmpty ? address : "\(host.username)@\(address)"
    }
}

/// The connections riding on one connection (it is their jump host). When it goes
/// down without being released, each is told first, so the session on it ends saying
/// which jump host was lost rather than "connection closed". Event-loop confined
/// except for `name`, set once before any connection rides on it.
final class JumpDependents: @unchecked Sendable {
    var name = ""
    private let lock = NSLock()
    private var riders: [ObjectIdentifier: FirstError] = [:]
    private var deliberate = false

    func add(_ failures: FirstError) { lock.withLock { riders[ObjectIdentifier(failures)] = failures } }
    func remove(_ failures: FirstError) { lock.withLock { riders[ObjectIdentifier(failures)] = nil } }
    func closingDeliberately() { lock.withLock { deliberate = true } }

    /// The connection is going down; `own` is what ended it, if known.
    func connectionEnded(own: Error?) {
        let (riders, deliberate) = lock.withLock { (Array(self.riders.values), self.deliberate) }
        guard !riders.isEmpty, !deliberate else { return }
        let message: String
        if case TransportError.connectionLost(let inner)? = own, inner.hasPrefix(Self.prefix) {
            // A hop further out went first: pass its words through unchanged.
            message = inner
        } else {
            message = Self.lostMessage(name: name, reason: own.map(Self.reason) ?? "the connection closed")
        }
        for rider in riders { rider.record(TransportError.connectionLost(message)) }
    }

    static let prefix = "Lost the connection to the jump host"

    static func lostMessage(name: String, reason: String) -> String {
        "\(prefix) \(name): \(reason)"
    }

    private static func reason(_ error: Error) -> String {
        if case TransportError.connectionLost(let text) = error { return text }
        return ErrorText.describe(error)
    }
}

/// First in a connection's pipeline: tells the connections riding on it that it went,
/// before the SSH handler behind it closes their channels.
final class JumpLossHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    private let dependents: JumpDependents
    private let failures: FirstError

    init(dependents: JumpDependents, failures: FirstError) {
        self.dependents = dependents
        self.failures = failures
    }

    func channelInactive(context: ChannelHandlerContext) {
        // By now `failures` holds what ended it, if it was an error (recorded by
        // ConnectionHandler or the keepalive before they closed the channel).
        dependents.connectionEnded(own: failures.value)
        context.fireChannelInactive()
    }
}

/// Between a `direct-tcpip` channel and an SSH handler running over it: the channel
/// speaks `SSHChannelData`, the handler bytes.
final class SSHChannelDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .channel = message.type, case .byteBuffer(let buffer) = message.data else { return }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }
}

extension SSHJumpHost: Equatable {
    /// The same connection.
    public static func == (a: SSHJumpHost, b: SSHJumpHost) -> Bool { a === b }
}
