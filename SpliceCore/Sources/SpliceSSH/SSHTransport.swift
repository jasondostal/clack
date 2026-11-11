import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import SpliceTransport

/// A `TerminalTransport` over SSH, built directly on swift-nio-ssh.
///
/// One TCP connection, one `session` channel with a PTY. The connection is torn down
/// when the session ends, whichever side ends it.
public final class SSHTransport: TerminalTransport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>

    private let connection: Channel
    private let session: Channel
    private let lifecycle: SessionLifecycle

    /// Connects, authenticates, opens a PTY (TERM=xterm-256color) of `size`, and starts
    /// the login shell or `host.startupCommand`.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator
    ) async throws -> SSHTransport {
        try await connect(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, hooks: ConnectHooks()
        )
    }

    /// Test seams. Not part of the public surface.
    struct ConnectHooks: Sendable {
        /// Called every time the client is about to offer a credential to the server.
        var onAuthAttempt: (@Sendable () -> Void)?
        var handshakeTimeout: TimeAmount = .seconds(20)
    }

    static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        hooks: ConnectHooks
    ) async throws -> SSHTransport {
        // Parse the key before touching the network: a bad key or passphrase is a local problem.
        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch credential {
        case .password(let password):
            offer = .password(.init(password: password))
        case .privateKey(let text, let passphrase):
            do {
                offer = .privateKey(.init(privateKey: try PrivateKeyParser.parse(openSSH: text, passphrase: passphrase)))
            } catch let failure as PrivateKeyParser.Failure {
                throw TransportError.authFailed(failure.message)
            }
        }

        let (stream, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        let lifecycle = SessionLifecycle(continuation: continuation)

        let group = MultiThreadedEventLoopGroup.singleton
        let loop = group.next()
        let handshake = HandshakeState(loop: loop, timeout: hooks.handshakeTimeout)
        let hostKeyDelegate = HostKeyDelegate(known: knownHostKey, validator: validateHostKey, handshake: handshake)
        let authDelegate = UserAuthDelegate(username: host.username, offer: offer, onAttempt: hooks.onAuthAttempt)

        let bootstrap = ClientBootstrap(group: loop)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    var config = SSHClientConfiguration(userAuthDelegate: authDelegate, serverAuthDelegate: hostKeyDelegate)
                    config.hostname = host.hostname
                    let ssh = NIOSSHHandler(role: .client(config), allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(ConnectionHandler(handshake: handshake, lifecycle: lifecycle))
                    handshake.armTimeout()
                }
            }

        let connection: Channel
        do {
            connection = try await bootstrap.connect(host: host.hostname, port: host.port).get()
        } catch {
            throw TransportError.connectFailed(ErrorText.connect(error, host: host.hostname, port: host.port))
        }
        connection.closeFuture.whenComplete { _ in
            handshake.fail(TransportError.connectFailed("The server closed the connection during the SSH handshake."))
        }

        do {
            let session = try await withTaskCancellationHandler {
                try await handshake.promise.futureResult.get()
                return try await openSession(
                    on: connection, lifecycle: lifecycle, size: size, command: host.startupCommand
                )
            } onCancel: {
                connection.close(promise: nil)
            }
            lifecycle.setOnFinish { connection.close(promise: nil) }
            return SSHTransport(events: stream, connection: connection, session: session, lifecycle: lifecycle)
        } catch {
            connection.close(promise: nil)
            if Task.isCancelled || error is CancellationError { throw TransportError.connectFailed("Cancelled.") }
            if let error = error as? TransportError { throw error }
            throw TransportError.connectFailed(ErrorText.protocolFailure(error))
        }
    }

    /// Opens the `session` channel, requests the PTY, then the shell or command.
    private static func openSession(
        on connection: Channel, lifecycle: SessionLifecycle, size: TerminalSize, command: String?
    ) async throws -> Channel {
        let sessionHandler = SessionHandler(lifecycle: lifecycle)
        let channelPromise = connection.eventLoop.makePromise(of: Channel.self)
        connection.eventLoop.execute {
            do {
                let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(channelPromise, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(sessionHandler)
                    }
                }
            } catch {
                channelPromise.fail(error)
            }
        }
        let session: Channel
        do {
            session = try await channelPromise.futureResult.get()
        } catch {
            throw TransportError.connectFailed("The server refused to open a session channel (\(ErrorText.protocolFailure(error))).")
        }

        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: max(size.cols, 1),
            terminalRowHeight: max(size.rows, 1),
            terminalPixelWidth: max(size.pixelWidth, 0),
            terminalPixelHeight: max(size.pixelHeight, 0),
            terminalModes: SSHTerminalModes([
                .VERASE: .init(rawValue: 0x7F), // backspace sends DEL, as SwiftTerm does
                SSHTerminalModes.Opcode(rawValue: 42): .init(rawValue: 1), // IUTF8
            ])
        )
        do {
            guard try await sessionHandler.request(pty, on: session).get() else {
                throw TransportError.connectFailed("The server refused to allocate a terminal (PTY).")
            }
            if let command, !command.isEmpty {
                let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
                guard try await sessionHandler.request(exec, on: session).get() else {
                    throw TransportError.connectFailed("The server refused to run the startup command.")
                }
            } else {
                guard try await sessionHandler.request(SSHChannelRequestEvent.ShellRequest(wantReply: true), on: session).get() else {
                    throw TransportError.connectFailed("The server refused to start a shell.")
                }
            }
        } catch let error as TransportError {
            throw error
        } catch {
            throw TransportError.connectFailed("The session closed while it was being set up (\(ErrorText.protocolFailure(error))).")
        }
        return session
    }

    private init(events: AsyncStream<TransportEvent>, connection: Channel, session: Channel, lifecycle: SessionLifecycle) {
        self.events = events
        self.connection = connection
        self.session = session
        self.lifecycle = lifecycle
    }

    /// Dropping the last reference without `close()` still tears the connection down.
    deinit {
        connection.close(promise: nil)
    }

    public func send(_ bytes: Data) async throws {
        guard lifecycle.isOpen else { throw TransportError.closed }
        if bytes.isEmpty { return }
        let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes)))
        do {
            try await session.writeAndFlush(data).get()
        } catch {
            throw TransportError.closed
        }
    }

    public func resize(_ size: TerminalSize) async throws {
        guard lifecycle.isOpen else { throw TransportError.closed }
        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: max(size.cols, 1),
            terminalRowHeight: max(size.rows, 1),
            terminalPixelWidth: max(size.pixelWidth, 0),
            terminalPixelHeight: max(size.pixelHeight, 0)
        )
        do {
            try await session.triggerUserOutboundEvent(request).get()
        } catch {
            throw TransportError.closed
        }
    }

    public func close() async {
        lifecycle.markUserClosed()
        let session = self.session
        let connection = self.connection
        connection.eventLoop.execute {
            // Polite channel close first, then drop TCP; a dead peer can't stall us.
            session.close(promise: nil)
            connection.close(promise: nil)
        }
        try? await session.closeFuture.get()
        try? await connection.closeFuture.get()
    }

    /// Exit status reported by the remote process, if any (diagnostics only).
    var remoteExitStatus: Int? { lifecycle.exitStatus }
}

// MARK: - Session lifecycle (shared between the handlers and the transport)

/// Owns the event stream and guarantees: output in order, exactly one `.closed`, then finish.
final class SessionLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private var finished = false
    private var userClosed = false
    private var cleanEnd = false
    private var firstError: Error?
    private var _exitStatus: Int?
    private var onFinish: (() -> Void)?

    init(continuation: AsyncStream<TransportEvent>.Continuation) {
        self.continuation = continuation
    }

    var isOpen: Bool { lock.withLock { !finished && !userClosed } }
    var exitStatus: Int? { lock.withLock { _exitStatus } }

    func yield(_ data: Data) {
        lock.withLock {
            guard !finished else { return }
            continuation.yield(.output(data))
        }
    }

    func recordError(_ error: Error) {
        lock.withLock { if firstError == nil { firstError = error } }
    }

    /// The remote side ended the session in an orderly way (EOF / exit-status / exit-signal).
    func markCleanEnd(exitStatus: Int? = nil) {
        lock.withLock {
            cleanEnd = true
            if let exitStatus { _exitStatus = exitStatus }
        }
    }

    func markUserClosed() {
        lock.withLock { userClosed = true }
    }

    func setOnFinish(_ action: @escaping () -> Void) {
        let runNow: Bool = lock.withLock {
            if finished { return true }
            onFinish = action
            return false
        }
        if runNow { action() }
    }

    func finish() {
        let action: (() -> Void)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let error: Error?
            if userClosed || cleanEnd {
                error = nil
            } else if let firstError {
                error = ErrorText.sessionError(firstError)
            } else {
                error = TransportError.connectFailed("The connection closed unexpectedly.")
            }
            continuation.yield(.closed(error))
            continuation.finish()
            let action = onFinish
            onFinish = nil
            return action
        }
        action?()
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
    private let lifecycle: SessionLifecycle
    private var authenticated = false

    init(handshake: HandshakeState, lifecycle: SessionLifecycle) {
        self.handshake = handshake
        self.lifecycle = lifecycle
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            authenticated = true
            handshake.succeed()
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if authenticated {
            lifecycle.recordError(error)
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

/// Offers exactly one credential. A second call means the server refused it.
final class UserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let offer: NIOSSHUserAuthenticationOffer.Offer
    private let onAttempt: (@Sendable () -> Void)?
    private var offered = false

    init(username: String, offer: NIOSSHUserAuthenticationOffer.Offer, onAttempt: (@Sendable () -> Void)?) {
        self.username = username
        self.offer = offer
        self.onAttempt = onAttempt
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let isPassword: Bool
        if case .password = offer { isPassword = true } else { isPassword = false }
        let kind = isPassword ? "password" : "publickey"

        if offered {
            let accepted = Self.describe(availableMethods)
            let message: String
            if isPassword {
                message = availableMethods.contains(.password)
                    ? "Permission denied: the server rejected the password for \(username)."
                    : "The server does not accept password authentication (it accepts: \(accepted))."
            } else {
                message = availableMethods.contains(.publicKey)
                    ? "Permission denied: the server rejected the key for \(username) (is it in authorized_keys?)."
                    : "The server does not accept key authentication (it accepts: \(accepted))."
            }
            nextChallengePromise.fail(TransportError.authFailed(message))
            return
        }
        guard availableMethods.contains(isPassword ? .password : .publicKey) else {
            nextChallengePromise.fail(TransportError.authFailed("The server does not accept \(kind) authentication (it accepts: \(Self.describe(availableMethods)))."))
            return
        }
        offered = true
        onAttempt?()
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "ssh-connection", offer: offer))
    }

    private static func describe(_ methods: NIOSSHAvailableUserAuthenticationMethods) -> String {
        var names: [String] = []
        if methods.contains(.publicKey) { names.append("publickey") }
        if methods.contains(.password) { names.append("password") }
        if methods.contains(.hostBased) { names.append("hostbased") }
        return names.isEmpty ? "nothing this client supports, e.g. keyboard-interactive only" : names.joined(separator: ", ")
    }
}

// MARK: - Session channel

/// Lives on the `session` child channel: output bytes, request replies, exit, close.
final class SessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let lifecycle: SessionLifecycle
    /// Replies to want-reply channel requests arrive in order (RFC 4254 §5.4).
    private var pendingReplies: [EventLoopPromise<Bool>] = []

    init(lifecycle: SessionLifecycle) {
        self.lifecycle = lifecycle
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
        case .channel, .stdErr:
            lifecycle.yield(Data(buffer.readableBytesView))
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
            lifecycle.markCleanEnd(exitStatus: status.exitStatus)
        case is SSHChannelRequestEvent.ExitSignal:
            lifecycle.markCleanEnd()
        case ChannelEvent.inputClosed:
            lifecycle.markCleanEnd()
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        lifecycle.recordError(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        let pending = pendingReplies
        pendingReplies.removeAll()
        pending.forEach { $0.fail(ChannelError.ioOnClosedChannel) }
        lifecycle.finish()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        lifecycle.finish()
    }
}

// MARK: - Error text

enum ErrorText {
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
        return describe(error)
    }

    /// An error that ended an established session, as the `.closed` payload.
    static func sessionError(_ error: Error) -> Error {
        if let error = error as? TransportError { return error }
        return TransportError.connectFailed("Connection lost: \(describe(error)).")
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
