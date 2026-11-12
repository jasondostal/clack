import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// What a command run with `SSHCommand.run` produced.
public struct SSHCommandResult: Sendable, Equatable {
    /// Exactly the bytes the command wrote; no terminal, so no CR/LF translation.
    public var stdout: Data
    public var stderr: Data
    /// The command's exit code. Nil if it was killed by a signal or the server sent none.
    public var exitStatus: Int?
    /// The signal name without "SIG" (e.g. "TERM") if the command was killed by one.
    public var exitSignal: String?
    /// The IP literal the TCP connection reached (no brackets for IPv6). Send follow-up
    /// traffic, such as mosh's UDP, here rather than re-resolving the host name.
    public var remoteAddress: String?
    public var remotePort: Int?
    /// Whether the command's session forwarded an agent (`run`'s `agent`).
    public var agentForwarding: SSHAgentForwardingStatus = .off

    public init(stdout: Data = Data(), stderr: Data = Data(), exitStatus: Int? = nil, exitSignal: String? = nil, remoteAddress: String? = nil, remotePort: Int? = nil) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitStatus = exitStatus
        self.exitSignal = exitSignal
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
    }
}

/// The command did not finish in time. `partial` holds whatever it had written so far.
public struct SSHCommandTimedOut: Error, CustomStringConvertible, Sendable {
    public var seconds: TimeInterval
    public var partial: SSHCommandResult
    public var description: String { "The remote command did not finish within \(Int(seconds)) seconds." }
}

/// One-shot remote commands over an `exec` channel without a PTY.
public enum SSHCommand {
    /// Connects, authenticates, runs `command` (through the user's login shell, as
    /// `ssh host command` does) and returns its output once the remote side closes the
    /// channel. The connection is closed afterwards.
    ///
    /// - `stdin` is written to the command, then EOF is sent (nil = EOF right away, like `ssh -n`).
    /// - `timeout` bounds the command itself, from the exec request until the channel
    ///   closes; connecting and the handshake have their own limits, and time spent in
    ///   `validateHostKey` (a user deciding) is not counted.
    ///
    /// - `agent`: forward an agent to the command (`ssh -A`), as for a terminal session;
    ///   nil (the default, and what mosh's bootstrap passes) asks for none.
    ///
    /// Throws `TransportError` for connect/auth/host-key failures and for a connection
    /// lost mid-command, and `SSHCommandTimedOut` when the timeout expires.
    public static func run(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        command: String,
        stdin: Data? = nil,
        timeout: TimeInterval = 30,
        options: SSHOptions = .default,
        agent: SSHAgentForwarding? = nil
    ) async throws -> SSHCommandResult {
        try await run(
            host: host, credential: credential, knownHostKey: knownHostKey, validateHostKey: validateHostKey,
            command: command, stdin: stdin, timeout: timeout, options: options, agent: agent, hooks: ConnectHooks()
        )
    }

    static func run(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        command: String,
        stdin: Data?,
        timeout: TimeInterval,
        options: SSHOptions,
        agent: SSHAgentForwarding? = nil,
        hooks: ConnectHooks
    ) async throws -> SSHCommandResult {
        let connection = try await SSHConnection.establish(
            host: host, credential: credential, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options, hooks: hooks
        )
        defer { connection.close() }
        let loop = connection.channel.eventLoop
        let collector = CommandCollector(promise: loop.makePromise(of: Void.self), failures: connection.failures)
        let handler = SessionHandler(sink: collector)

        return try await withTaskCancellationHandler {
            let session = try await connection.openSession(handler)
            SSHConnection.sendEnvironment(options.environment, on: session)
            let agentReply = agent.map { connection.requestAgentForwarding($0, on: session, handler: handler) }
            let accepted: Bool
            do {
                accepted = try await handler.request(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true), on: session).get()
            } catch {
                throw TransportError.connectFailed("The session closed while it was being set up (\(ErrorText.protocolFailure(error))).")
            }
            guard accepted else { throw TransportError.connectFailed("The server refused to run the command.") }
            let agentStatus = await SSHConnection.agentStatus(agentReply, agent: agent)

            let deadline = loop.scheduleTask(in: .nanoseconds(Int64(max(timeout, 0) * 1_000_000_000))) {
                collector.timedOut(seconds: timeout)
                // Drop TCP, not just the channel: sshd holds a channel close until the
                // command exits, which is what we are giving up on.
                connection.close()
            }
            defer { deadline.cancel() }

            if let stdin, !stdin.isEmpty {
                let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: stdin)))
                session.writeAndFlush(data, promise: nil)
            }
            // EOF on our side: the command sees end of input.
            session.close(mode: .output, promise: nil)

            try? await collector.promise.futureResult.get()
            var result = try collector.result()
            result.remoteAddress = connection.remoteAddress
            result.remotePort = connection.remotePort
            result.agentForwarding = agentStatus
            return result
        } onCancel: {
            connection.close()
        }
    }
}

/// Collects an exec channel's output; completes `promise` when the channel is gone.
final class CommandCollector: SessionSink, @unchecked Sendable {
    let promise: EventLoopPromise<Void>
    private let failures: FirstError
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private var exitStatus: Int?
    private var exitSignal: String?
    private var remoteEnded = false
    private var closed = false
    private var timeoutSeconds: TimeInterval?

    init(promise: EventLoopPromise<Void>, failures: FirstError) {
        self.promise = promise
        self.failures = failures
    }

    func received(_ data: Data, stderr isStderr: Bool) {
        lock.withLock {
            if isStderr { stderr.append(data) } else { stdout.append(data) }
        }
    }

    func remoteEnded(exitStatus: Int?, exitSignal: String?) {
        lock.withLock {
            remoteEnded = true
            if let exitStatus { self.exitStatus = exitStatus }
            if let exitSignal { self.exitSignal = exitSignal }
        }
    }

    func channelFailed(_ error: Error) {
        failures.record(error)
    }

    func channelClosed() {
        lock.withLock { closed = true }
        promise.succeed(())
    }

    /// The deadline passed. Ignored if the channel already closed (both run on the event loop).
    func timedOut(seconds: TimeInterval) {
        lock.withLock { if !closed { timeoutSeconds = seconds } }
    }

    func result() throws -> SSHCommandResult {
        let (result, timeout, ended) = lock.withLock {
            (SSHCommandResult(stdout: stdout, stderr: stderr, exitStatus: exitStatus, exitSignal: exitSignal), timeoutSeconds, remoteEnded)
        }
        if let timeout {
            throw SSHCommandTimedOut(seconds: timeout, partial: result)
        }
        if !ended, let failure = failures.value {
            throw ErrorText.sessionError(failure)
        }
        if !ended {
            throw TransportError.connectionLost("The connection closed before the command finished.")
        }
        return result
    }
}
