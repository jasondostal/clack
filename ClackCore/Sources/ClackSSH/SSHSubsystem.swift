import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// A byte pipe to an SSH subsystem (e.g. `sftp`) on its own authenticated connection.
///
/// Uses the same connect, host key and auth path as `SSHTransport` and `SSHCommand`.
/// Bytes the server writes on the channel's stdout arrive in order through `onData`;
/// stderr is dropped. `onClose` is called exactly once when the channel (or the whole
/// connection) is gone: nil for an orderly end or `close()`, otherwise the
/// `TransportError` that ended it.
public final class SSHSubsystem: @unchecked Sendable {
    private let connection: SSHConnection
    private let session: Channel
    private let sink: SubsystemSink

    /// The IP literal the TCP connection reached.
    public var remoteAddress: String? { connection.remoteAddress }

    /// Connects, authenticates and starts `subsystem` on a session channel.
    public static func open(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        subsystem: String,
        options: SSHOptions = .default
    ) async throws -> SSHSubsystem {
        let connection = try await SSHConnection.establish(
            host: host, credential: credential, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options, hooks: ConnectHooks()
        )
        let sink = SubsystemSink(failures: connection.failures)
        let handler = SessionHandler(sink: sink)
        do {
            let session = try await withTaskCancellationHandler {
                let session = try await connection.openSession(handler)
                let accepted: Bool
                do {
                    accepted = try await handler.request(
                        SSHChannelRequestEvent.SubsystemRequest(subsystem: subsystem, wantReply: true), on: session
                    ).get()
                } catch {
                    throw TransportError.connectFailed("The session closed while it was being set up (\(ErrorText.protocolFailure(error))).")
                }
                guard accepted else {
                    throw TransportError.connectFailed("The server refused to start the \(subsystem) subsystem (is it enabled in sshd_config?).")
                }
                return session
            } onCancel: {
                connection.close()
            }
            // When the subsystem channel goes, the connection has no other use.
            sink.setOnClosed { connection.close() }
            return SSHSubsystem(connection: connection, session: session, sink: sink)
        } catch {
            connection.close()
            if Task.isCancelled || error is CancellationError { throw TransportError.connectFailed("Cancelled.") }
            if let error = error as? TransportError { throw error }
            throw TransportError.connectFailed(ErrorText.protocolFailure(error))
        }
    }

    private init(connection: SSHConnection, session: Channel, sink: SubsystemSink) {
        self.connection = connection
        self.session = session
        self.sink = sink
    }

    deinit {
        connection.close()
    }

    /// Starts delivery. Bytes that arrived before this call are delivered first. Call once.
    public func start(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        sink.attach(onData: onData, onClose: onClose)
    }

    /// Queues `data` on the channel, in call order. Fails if the channel is closed.
    /// swift-nio-ssh splits it to the peer's packet size and holds it for window space.
    public func write(_ data: Data) async throws {
        guard sink.isOpen else { throw TransportError.closed }
        let message = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: data)))
        do {
            try await session.writeAndFlush(message).get()
        } catch {
            throw TransportError.closed
        }
    }

    /// Queues `data` without waiting for it to be written. Calls are written in the order
    /// they are made (each is queued on the event loop, never run inline, so this is
    /// safe to call while holding a lock that `onData`/`onClose` also take).
    public func send(_ data: Data) {
        guard sink.isOpen else { return }
        let session = self.session
        let message = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: data)))
        session.eventLoop.execute {
            session.writeAndFlush(message, promise: nil)
        }
    }

    /// Closes the channel and the connection. Idempotent; `onClose` gets nil.
    public func close() {
        sink.markUserClosed()
        let session = self.session
        let connection = self.connection.channel
        connection.eventLoop.execute {
            session.close(promise: nil)
            connection.close(promise: nil)
        }
    }
}

/// Buffers until a consumer attaches, then forwards. Reports the close once.
final class SubsystemSink: SessionSink, @unchecked Sendable {
    private let lock = NSLock()
    private let failures: FirstError
    private var buffered: [Data] = []
    private var onData: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var onClosedInternal: (() -> Void)?
    private var closed = false
    private var closeReported = false
    private var userClosed = false
    private var remoteEnded = false

    init(failures: FirstError) {
        self.failures = failures
    }

    var isOpen: Bool { lock.withLock { !closed && !userClosed } }

    func attach(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        let (pending, alreadyClosed): ([Data], Bool) = lock.withLock {
            self.onData = onData
            self.onClose = onClose
            let pending = buffered
            buffered.removeAll()
            return (pending, closed)
        }
        pending.forEach(onData)
        if alreadyClosed { reportClose() }
    }

    func setOnClosed(_ action: @escaping () -> Void) {
        let runNow: Bool = lock.withLock {
            if closed { return true }
            onClosedInternal = action
            return false
        }
        if runNow { action() }
    }

    func markUserClosed() {
        lock.withLock { userClosed = true }
    }

    func received(_ data: Data, stderr: Bool) {
        guard !stderr else { return }
        let target: (@Sendable (Data) -> Void)? = lock.withLock {
            if onData == nil { buffered.append(data) }
            return onData
        }
        target?(data)
    }

    func remoteEnded(exitStatus: Int?, exitSignal: String?) {
        lock.withLock { remoteEnded = true }
    }

    func channelFailed(_ error: Error) {
        failures.record(error)
    }

    func channelClosed() {
        let action: (() -> Void)? = lock.withLock {
            closed = true
            let action = onClosedInternal
            onClosedInternal = nil
            return action
        }
        action?()
        reportClose()
    }

    private func reportClose() {
        let (callback, error): ((@Sendable (Error?) -> Void)?, Error?) = lock.withLock {
            guard let onClose, !closeReported else { return (nil, nil) }
            closeReported = true
            if userClosed { return (onClose, nil) }
            if let first = failures.value { return (onClose, ErrorText.sessionError(first)) }
            if remoteEnded { return (onClose, nil) }
            return (onClose, TransportError.connectionLost("The connection closed unexpectedly."))
        }
        callback?(error)
    }
}
