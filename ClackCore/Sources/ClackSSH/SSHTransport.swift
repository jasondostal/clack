import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// A `TerminalTransport` over SSH, built directly on swift-nio-ssh.
///
/// One TCP connection, one `session` channel with a PTY. The connection is torn down
/// when the session ends, whichever side ends it.
public final class SSHTransport: TerminalTransport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>

    private let connection: SSHConnection
    private let session: Channel
    private let lifecycle: SessionLifecycle

    /// The IP literal the TCP connection reached (what `host.hostname` resolved to).
    /// nil through a jump host.
    public var remoteAddress: String? { connection.remoteAddress }

    /// The port forwards running over this connection (nil when none were asked for).
    /// They stop when the session ends.
    public let forwarder: SSHPortForwarder?

    /// Whether this session forwards an agent: off (not asked for), active, or refused
    /// by the server (the session runs anyway).
    public let agentForwarding: SSHAgentForwardingStatus

    /// Connects, authenticates, opens a PTY (TERM=xterm-256color) of `size`, and starts
    /// the login shell or `host.startupCommand`. Uses `SSHOptions.default`.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator
    ) async throws -> SSHTransport {
        try await connect(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: .default, hooks: ConnectHooks()
        )
    }

    /// As above, with explicit keepalive and environment settings, port forwards to run
    /// while the session is up (each rule's result is in `forwarder`; a rule that can't
    /// listen never fails the connect), and agent forwarding (`agent`: asked for on this
    /// session only, never on its jump hosts; a server that refuses it doesn't fail the
    /// connect, see `agentForwarding`).
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: SSHOptions,
        forwards: [PortForward] = [],
        agent: SSHAgentForwarding? = nil
    ) async throws -> SSHTransport {
        try await connect(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options, forwards: forwards, agent: agent, hooks: ConnectHooks()
        )
    }

    /// Test seams. Not part of the public surface.
    typealias ConnectHooks = ClackSSH.ConnectHooks

    static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: SSHOptions = .default,
        forwards: [PortForward] = [],
        agent: SSHAgentForwarding? = nil,
        hooks: ConnectHooks
    ) async throws -> SSHTransport {
        let connection = try await SSHConnection.establish(
            host: host, credential: credential, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options, hooks: hooks
        )
        let (stream, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        let lifecycle = SessionLifecycle(continuation: continuation, failures: connection.failures)
        do {
            let (session, agentStatus) = try await withTaskCancellationHandler {
                try await openSession(
                    on: connection, lifecycle: lifecycle, size: size,
                    command: host.startupCommand, environment: options.environment, agent: agent
                )
            } onCancel: {
                connection.close()
            }
            lifecycle.setOnFinish { connection.close() }
            let forwarder = forwards.isEmpty ? nil : await SSHPortForwarder.start(on: connection, rules: forwards)
            return SSHTransport(events: stream, connection: connection, session: session, lifecycle: lifecycle,
                                forwarder: forwarder, agentForwarding: agentStatus)
        } catch {
            connection.close()
            if Task.isCancelled || error is CancellationError { throw TransportError.connectFailed("Cancelled.") }
            if let error = error as? TransportError { throw error }
            throw TransportError.connectFailed(ErrorText.protocolFailure(error))
        }
    }

    /// Opens the `session` channel, requests the PTY, environment and agent forwarding,
    /// then the shell or command. The agent request goes before the shell (so its
    /// SSH_AUTH_SOCK is set) without waiting for its reply: replies come in order.
    private static func openSession(
        on connection: SSHConnection, lifecycle: SessionLifecycle, size: TerminalSize,
        command: String?, environment: [String: String], agent: SSHAgentForwarding?
    ) async throws -> (Channel, SSHAgentForwardingStatus) {
        let sessionHandler = SessionHandler(sink: lifecycle)
        let session = try await connection.openSession(sessionHandler)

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
            SSHConnection.sendEnvironment(environment, on: session)
            let agentReply = agent.map { connection.requestAgentForwarding($0, on: session, handler: sessionHandler) }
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
            return (session, await SSHConnection.agentStatus(agentReply, agent: agent))
        } catch let error as TransportError {
            throw error
        } catch {
            throw TransportError.connectFailed("The session closed while it was being set up (\(ErrorText.protocolFailure(error))).")
        }
    }

    private init(events: AsyncStream<TransportEvent>, connection: SSHConnection, session: Channel, lifecycle: SessionLifecycle,
                 forwarder: SSHPortForwarder?, agentForwarding: SSHAgentForwardingStatus) {
        self.events = events
        self.connection = connection
        self.session = session
        self.lifecycle = lifecycle
        self.forwarder = forwarder
        self.agentForwarding = agentForwarding
    }

    /// Dropping the last reference without `close()` still tears the connection down.
    deinit {
        connection.close()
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
        let connection = self.connection.channel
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
final class SessionLifecycle: SessionSink, @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let failures: FirstError
    private var finished = false
    private var userClosed = false
    private var cleanEnd = false
    private var _exitStatus: Int?
    private var onFinish: (() -> Void)?

    init(continuation: AsyncStream<TransportEvent>.Continuation, failures: FirstError) {
        self.continuation = continuation
        self.failures = failures
    }

    var isOpen: Bool { lock.withLock { !finished && !userClosed } }
    var exitStatus: Int? { lock.withLock { _exitStatus } }

    // A PTY merges the streams anyway; whatever arrives goes to the terminal.
    func received(_ data: Data, stderr: Bool) {
        lock.withLock {
            guard !finished else { return }
            continuation.yield(.output(data))
        }
    }

    /// The remote side ended the session in an orderly way (EOF / exit-status / exit-signal).
    func remoteEnded(exitStatus: Int?, exitSignal: String?) {
        lock.withLock {
            cleanEnd = true
            if let exitStatus { _exitStatus = exitStatus }
        }
    }

    func channelFailed(_ error: Error) {
        failures.record(error)
    }

    func channelClosed() {
        finish()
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
            } else if let first = failures.value {
                error = ErrorText.sessionError(first)
            } else {
                // Arguably connectionLost: the session was established. Kept for compatibility.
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
