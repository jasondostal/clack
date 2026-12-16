import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import ClackTransport

/// Connection-level settings shared by `SSHTransport` and `SSHCommand`.
public struct SSHOptions: Sendable, Equatable {
    /// Seconds between keepalive probes once logged in; nil or <= 0 turns them off.
    /// A probe is an SSH global request with want-reply that every server must answer;
    /// any packet from the server also counts as a sign of life.
    public var keepaliveInterval: TimeInterval?
    /// After this many probes in a row go unanswered the connection is closed and the
    /// session ends with `TransportError.connectionLost`.
    public var keepaliveMaxMissed: Int
    /// Sent as `env` requests before the shell or command starts. Servers apply only the
    /// names their `AcceptEnv` allows (commonly `LANG LC_*`) and ignore the rest; a refusal
    /// never fails the session.
    public var environment: [String: String]
    /// Reach the server through this jump host (a `direct-tcpip` channel it opens)
    /// instead of a TCP connection of our own. nil = `SSHJumpHost.current`, which is
    /// nil unless the caller set it: then direct.
    public var jumpHost: SSHJumpHost?

    public init(
        keepaliveInterval: TimeInterval? = 30,
        keepaliveMaxMissed: Int = 3,
        environment: [String: String] = SSHOptions.localeEnvironment(),
        jumpHost: SSHJumpHost? = nil
    ) {
        self.keepaliveInterval = keepaliveInterval
        self.keepaliveMaxMissed = keepaliveMaxMissed
        self.environment = environment
        self.jumpHost = jumpHost
    }

    /// Keepalive every 30 s, 3 missed = lost; LANG/LC_* from this process's environment.
    public static var `default`: SSHOptions { SSHOptions() }

    /// LANG and LC_* from `environment`, which is what OpenSSH's `SendEnv LANG LC_*` sends.
    /// Empty on iOS, where apps have no locale variables: the app should pass its own.
    public static func localeEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        environment.filter { name, value in
            !value.isEmpty && (name == "LANG" || name.hasPrefix("LC_"))
        }
    }
}

/// Test seams. Not part of the public surface.
struct ConnectHooks: Sendable {
    /// Called every time the client is about to offer a credential to the server.
    var onAuthAttempt: (@Sendable () -> Void)?
    var handshakeTimeout: TimeAmount = .seconds(20)
}

/// The first error that ended an authenticated connection or one of its channels.
final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    func record(_ error: Error) { lock.withLock { if stored == nil { stored = error } } }
    var value: Error? { lock.withLock { stored } }
}

/// An authenticated SSH connection (TCP, key exchange, host key check, user auth) that
/// channels can be opened on. Shared by the PTY transport and the exec API.
final class SSHConnection: @unchecked Sendable {
    let channel: Channel
    /// What ended the connection, if it ended badly after login.
    let failures: FirstError
    /// The IP literal the TCP connection actually reached (no brackets for IPv6). nil
    /// through a jump host: the TCP connection to the server is the jump host's, and
    /// its address is not one to send anything else (mosh's UDP) to.
    let remoteAddress: String?
    let remotePort: Int?
    /// The connections that use this one as their jump host.
    let dependents: JumpDependents
    /// The jump host this connection runs through, if any.
    let jumpHost: SSHJumpHost?
    /// Channels the server opens (agent forwarding's, once a session asked for it).
    let inbound: InboundChannels

    private init(channel: Channel, failures: FirstError, dependents: JumpDependents, jumpHost: SSHJumpHost?,
                 inbound: InboundChannels) {
        self.channel = channel
        self.failures = failures
        self.dependents = dependents
        self.jumpHost = jumpHost
        self.inbound = inbound
        self.remoteAddress = jumpHost == nil ? channel.remoteAddress?.ipAddress : nil
        self.remotePort = jumpHost == nil ? channel.remoteAddress?.port : nil
    }

    static func establish(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: SSHOptions,
        hooks: ConnectHooks
    ) async throws -> SSHConnection {
        // Parse the key before touching the network: a bad key or passphrase is a local problem.
        let primary: UserAuthDelegate.Primary
        switch credential {
        case .password(let password):
            primary = .password(password)
        case .privateKey(let text, let passphrase):
            do {
                primary = .key(try PrivateKeyParser.parse(openSSH: text, passphrase: passphrase))
            } catch let failure as PrivateKeyParser.Failure {
                throw TransportError.authFailed(failure.message)
            }
        case .signingKey(let handle):
            // swift-nio-ssh signs with it directly (Secure Enclave keys included).
            guard let key = handle as? SSHSigningKey else {
                throw TransportError.authFailed("This kind of key (\(handle.algorithm)) can't be used for SSH.")
            }
            primary = .key(key.key)
        }

        let failures = FirstError()
        let dependents = JumpDependents()
        let jump = options.jumpHost ?? SSHJumpHost.current
        // A tunnelled connection lives on its jump host's event loop (it is a child channel).
        let loop = jump?.connection.channel.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
        let handshake = HandshakeState(loop: loop, timeout: hooks.handshakeTimeout)
        let hostKeyDelegate = HostKeyDelegate(known: knownHostKey, validator: validateHostKey, handshake: handshake)
        let authDelegate = UserAuthDelegate(username: host.username, primary: primary,
                                            responder: KeyboardInteractive.responder,
                                            onAttempt: hooks.onAuthAttempt, handshake: handshake)
        let keepalive = Keepalive(options: options, failures: failures)
        let kexInit = KexInitBox()
        // Refuses every channel the server opens until a session asks for agent forwarding.
        let inbound = InboundChannels()

        // The SSH client's handlers, on a TCP channel or a jump host's direct-tcpip channel.
        let install: @Sendable (Channel) throws -> Void = { channel in
            let config = SSHClientConfiguration(userAuthDelegate: authDelegate, serverAuthDelegate: hostKeyDelegate)
            let ssh = NIOSSHHandler(role: .client(config), allocator: channel.allocator,
                                    inboundChildChannelInitializer: { child, type in inbound.initialize(child, type: type) })
            try channel.pipeline.syncOperations.addHandler(JumpLossHandler(dependents: dependents, failures: failures))
            try channel.pipeline.syncOperations.addHandler(InboundActivityHandler(keepalive: keepalive, kexInit: kexInit))
            try channel.pipeline.syncOperations.addHandler(ssh)
            try channel.pipeline.syncOperations.addHandler(
                ConnectionHandler(handshake: handshake, failures: failures, keepalive: keepalive)
            )
            handshake.armTimeout()
        }

        let channel: Channel
        if let jump {
            do {
                channel = try await jump.openTunnel(to: host.hostname, port: host.port, failures: failures, initialize: install)
            } catch {
                handshake.fail(error)  // settles its promise: nothing else will now
                throw error
            }
        } else {
            let bootstrap = ClientBootstrap(group: loop)
                .connectTimeout(.seconds(15))
                .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
                .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture { try install(channel) }
                }
            do {
                channel = try await bootstrap.connect(host: host.hostname, port: host.port).get()
            } catch {
                throw TransportError.connectFailed(ErrorText.connect(error, host: host.hostname, port: host.port))
            }
        }
        channel.closeFuture.whenComplete { _ in
            handshake.fail(TransportError.connectFailed("The server closed the connection during the SSH handshake."))
            keepalive.stop()
            authDelegate.cancelPendingQuestion()
        }

        do {
            try await withTaskCancellationHandler {
                try await handshake.promise.futureResult.get()
            } onCancel: {
                channel.close(promise: nil)
            }
            return SSHConnection(channel: channel, failures: failures, dependents: dependents, jumpHost: jump,
                                 inbound: inbound)
        } catch {
            channel.close(promise: nil)
            if Task.isCancelled || error is CancellationError { throw TransportError.connectFailed("Cancelled.") }
            // The responder's own error (the user cancelled a prompt): passed through as is.
            if let asked = authDelegate.responderFailure.value {
                if asked is CancellationError { throw TransportError.connectFailed("Cancelled.") }
                throw asked
            }
            if let error = error as? TransportError { throw error }
            if let ssh = error as? NIOSSHError, ssh.type == .keyExchangeNegotiationFailure,
               let mismatch = kexInit.value?.mismatchDescription {
                throw TransportError.connectFailed(mismatch)
            }
            if let ssh = error as? NIOSSHError, ssh.type == .noCommonRSASignatureAlgorithm {
                throw TransportError.authFailed(ErrorText.noSHA2RSA)
            }
            throw TransportError.connectFailed(ErrorText.protocolFailure(error))
        }
    }

    /// Opens a `session` channel with `handler` installed on it.
    func openSession(_ handler: SessionHandler) async throws -> Channel {
        let connection = self.channel
        let promise = connection.eventLoop.makePromise(of: Channel.self)
        connection.eventLoop.execute {
            do {
                let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(handler)
                    }
                }
            } catch {
                promise.fail(error)
            }
        }
        do {
            return try await promise.futureResult.get()
        } catch {
            throw TransportError.connectFailed("The server refused to open a session channel (\(ErrorText.protocolFailure(error))).")
        }
    }

    /// Fire-and-forget `env` requests, sorted by name so the order is stable.
    static func sendEnvironment(_ environment: [String: String], on session: Channel) {
        for (name, value) in environment.sorted(by: { $0.key < $1.key }) {
            let request = SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: name, value: value)
            session.triggerUserOutboundEvent(request, promise: nil)
        }
    }

    func close() {
        channel.close(promise: nil)
    }
}

// MARK: - Handshake

/// Completion of the connect phase (key exchange + host key + user auth). Event-loop confined.
final class HandshakeState: @unchecked Sendable {
    let loop: EventLoop
    let promise: EventLoopPromise<Void>
    private let timeoutAmount: TimeAmount
    private var done = false
    private var timeout: Scheduled<Void>?

    init(loop: EventLoop, timeout: TimeAmount) {
        self.loop = loop
        self.promise = loop.makePromise(of: Void.self)
        self.timeoutAmount = timeout
    }

    /// (Re)starts the handshake watchdog. Paused while the user decides about a host key.
    func armTimeout() {
        loop.preconditionInEventLoop()
        timeout?.cancel()
        guard !done else { return }
        timeout = loop.scheduleTask(in: timeoutAmount) { [self] in
            fail(TransportError.connectFailed("Timed out during the SSH handshake."))
        }
    }

    func pauseTimeout() {
        loop.preconditionInEventLoop()
        timeout?.cancel()
        timeout = nil
    }

    func succeed() {
        loop.execute { [self] in
            guard !done else { return }
            done = true
            timeout?.cancel()
            promise.succeed(())
        }
    }

    func fail(_ error: Error) {
        loop.execute { [self] in
            guard !done else { return }
            done = true
            timeout?.cancel()
            promise.fail(error)
        }
    }
}

/// Sits behind `NIOSSHHandler` on the TCP channel: notices auth success and errors.
final class ConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private let handshake: HandshakeState
    private let failures: FirstError
    private let keepalive: Keepalive
    private var authenticated = false

    init(handshake: HandshakeState, failures: FirstError, keepalive: Keepalive) {
        self.handshake = handshake
        self.failures = failures
        self.keepalive = keepalive
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            authenticated = true
            handshake.succeed()
            keepalive.start(on: context.channel)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if authenticated {
            failures.record(error)
        } else {
            handshake.fail(error)
        }
        context.close(promise: nil)
    }
}

/// Host key trust-on-first-use: hands the presented key to the app's validator.
final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let known: HostKey?
    private let validator: HostKeyValidator
    private let handshake: HandshakeState
    /// Set once the user accepted a key; later key exchanges must present the same one.
    private var accepted: HostKey?

    init(known: HostKey?, validator: @escaping HostKeyValidator, handshake: HandshakeState) {
        self.known = known
        self.validator = validator
        self.handshake = handshake
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = HostKey(hostKey)
        if let accepted {
            if accepted == presented {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(TransportError.hostKeyMismatch(expected: accepted.fingerprint, got: presented.fingerprint))
            }
            return
        }

        handshake.pauseTimeout()
        let loop = validationCompletePromise.futureResult.eventLoop
        let known = self.known
        let validator = self.validator
        Task {
            let trusted = await validator(presented, known)
            loop.execute { [self] in
                handshake.armTimeout()
                if trusted {
                    accepted = presented
                    validationCompletePromise.succeed(())
                } else if let known, known != presented {
                    validationCompletePromise.fail(TransportError.hostKeyMismatch(expected: known.fingerprint, got: presented.fingerprint))
                } else {
                    validationCompletePromise.fail(TransportError.hostKeyRejected)
                }
            }
        }
    }
}

// MARK: - Keepalive

/// Application-level keepalive, like OpenSSH's ServerAliveInterval / ServerAliveCountMax.
///
/// swift-nio-ssh only exposes TCP-forwarding global requests, so the probe is a
/// want-reply `cancel-tcpip-forward` for a forward this connection never set up: a
/// no-op every RFC 4254 server must answer (with REQUEST_FAILURE). Anything arriving from
/// the server, the reply included, resets the miss count. Event-loop confined.
final class Keepalive: @unchecked Sendable {
    private let interval: TimeAmount?
    private let maxMissed: Int
    private let failures: FirstError
    private var unanswered = 0
    private var task: RepeatedTask?
    private var stopped = false

    /// The probe on the wire. The host string only shows up in server debug logs.
    static let probe = GlobalRequest.TCPForwardingRequest.cancel(host: "keepalive@openssh.com", port: 0)

    init(options: SSHOptions, failures: FirstError) {
        if let seconds = options.keepaliveInterval, seconds > 0 {
            interval = .nanoseconds(Int64(seconds * 1_000_000_000))
        } else {
            interval = nil
        }
        maxMissed = max(options.keepaliveMaxMissed, 1)
        self.failures = failures
    }

    func start(on channel: Channel) {
        channel.eventLoop.preconditionInEventLoop()
        guard let interval, task == nil, !stopped else { return }
        task = channel.eventLoop.scheduleRepeatedTask(initialDelay: interval, delay: interval) { [weak self, weak channel] task in
            guard let self, let channel else { return task.cancel() }
            self.tick(channel)
        }
    }

    func noteActivity() {
        unanswered = 0
    }

    func stop() {
        stopped = true
        task?.cancel()
        task = nil
    }

    private func tick(_ channel: Channel) {
        if unanswered >= maxMissed {
            let seconds = interval.map { Double($0.nanoseconds) / 1e9 } ?? 0
            let probes = unanswered == 1 ? "1 keepalive" : "\(unanswered) keepalives"
            failures.record(TransportError.connectionLost(
                "The server stopped responding (no reply to \(probes) in \(Self.format(seconds * Double(unanswered))) s)."
            ))
            stop()
            channel.close(promise: nil)
            return
        }
        guard let ssh = try? channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
        unanswered += 1
        // The reply (REQUEST_FAILURE, normally) needs no handling of its own: its bytes
        // arriving is what resets the count, via InboundActivityHandler.
        ssh.sendTCPForwardingRequest(Self.probe, promise: nil)
    }

    private static func format(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(format: "%.1f", seconds)
    }
}

// MARK: - Session channel

/// Where a `SessionHandler` delivers what happens on its channel.
protocol SessionSink: AnyObject {
    func received(_ data: Data, stderr: Bool)
    /// exit-status, exit-signal or EOF from the remote side.
    func remoteEnded(exitStatus: Int?, exitSignal: String?)
    func channelFailed(_ error: Error)
    /// The channel is gone. Called once.
    func channelClosed()
}

/// Lives on a `session` child channel: output bytes, request replies, exit, close.
final class SessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    // With no sink, pass stdout down the pipeline as ByteBuffer (non-PTY exec).
    private let sink: SessionSink?
    /// Replies to want-reply channel requests arrive in order (RFC 4254 §5.4).
    private var pendingReplies: [EventLoopPromise<Bool>] = []
    private var closed = false

    init(sink: SessionSink?) {
        self.sink = sink
    }

    /// Sends a want-reply request; succeeds with whether the server said yes.
    func request(_ event: Any, on channel: Channel) -> EventLoopFuture<Bool> {
        channel.eventLoop.flatSubmit { [self] in
            let promise = channel.eventLoop.makePromise(of: Bool.self)
            pendingReplies.append(promise)
            channel.triggerUserOutboundEvent(event).whenFailure { [self] error in
                pendingReplies.removeAll { $0.futureResult === promise.futureResult }
                promise.fail(error)
            }
            return promise.futureResult
        }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // Keep the channel up after the server's EOF so exit-status still arrives.
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        switch message.type {
        case .channel:
            if let sink { sink.received(Data(buffer.readableBytesView), stderr: false) }
            else { context.fireChannelRead(NIOAny(buffer)) }
        case .stdErr:
            sink?.received(Data(buffer.readableBytesView), stderr: true)
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            if !pendingReplies.isEmpty { pendingReplies.removeFirst().succeed(true) }
        case is ChannelFailureEvent:
            if !pendingReplies.isEmpty { pendingReplies.removeFirst().succeed(false) }
        case let status as SSHChannelRequestEvent.ExitStatus:
            sink?.remoteEnded(exitStatus: status.exitStatus, exitSignal: nil)
        case let signal as SSHChannelRequestEvent.ExitSignal:
            sink?.remoteEnded(exitStatus: nil, exitSignal: signal.signalName)
        case ChannelEvent.inputClosed:
            if sink == nil { context.close(promise: nil) }
            sink?.remoteEnded(exitStatus: nil, exitSignal: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        sink?.channelFailed(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish()
    }

    private func finish() {
        let pending = pendingReplies
        pendingReplies.removeAll()
        pending.forEach { $0.fail(ChannelError.ioOnClosedChannel) }
        guard !closed else { return }
        closed = true
        sink?.channelClosed()
    }
}

// MARK: - Error text

enum ErrorText {
    static let noSHA2RSA = "The server only accepts SHA-1 RSA signatures (ssh-rsa), which this client never makes. Use an Ed25519 or ECDSA key, or update the server (OpenSSH 7.2 and later take rsa-sha2-256/512)."

    static func connect(_ error: Error, host: String, port: Int) -> String {
        let target = "\(host):\(port)"
        if let error = error as? NIOConnectionError {
            if let first = error.connectionErrors.first {
                return "Could not connect to \(target): \(describe(first.error))."
            }
            if error.dnsAError != nil || error.dnsAAAAError != nil {
                return "Could not resolve \(host)."
            }
            return "Could not connect to \(target)."
        }
        return "Could not connect to \(target): \(describe(error))."
    }

    static func protocolFailure(_ error: Error) -> String {
        if let error = error as? TransportError { return "\(error)" }
        if let ssh = error as? NIOSSHError, ssh.type == .keyExchangeNegotiationFailure {
            return "The server and this client have no key exchange, cipher or host key type in common (this client supports ed25519, ECDSA and RSA (rsa-sha2-512/256) host keys)."
        }
        if let ssh = error as? NIOSSHError, ssh.type == .rsaKeyTooSmall {
            return "The server's RSA host key is shorter than 2048 bits; this client refuses keys that weak."
        }
        if let ssh = error as? NIOSSHError, ssh.type == .noCommonRSASignatureAlgorithm {
            return noSHA2RSA
        }
        return describe(error)
    }

    /// An error that ended an established session, as the `.closed` payload.
    static func sessionError(_ error: Error) -> Error {
        if let error = error as? TransportError { return error }
        return TransportError.connectionLost(describe(error))
    }

    static func describe(_ error: Error) -> String {
        if let io = error as? IOError {
            return String(cString: strerror(io.errnoCode))
        }
        if let channel = error as? ChannelError {
            switch channel {
            case .connectTimeout: return "timed out"
            case .eof, .ioOnClosedChannel, .alreadyClosed, .outputClosed: return "connection closed"
            default: return "\(channel)"
            }
        }
        if let ssh = error as? NIOSSHError {
            return "SSH protocol error: \(ssh)"
        }
        return String(describing: error)
    }
}
