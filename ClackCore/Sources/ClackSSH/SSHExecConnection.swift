import ClackTransport
import NIOCore
import NIOSSH

/// Non-PTY byte streams sharing one login. Only used inside ClackCore.
/// The caller keeps this object alive for the lifetime of all its channels.
package final class SSHExecConnection: Sendable {
    private let connection: SSHConnection

    package init(host: HostProfile, credential: Credential, knownHostKey: HostKey?,
                 validateHostKey: @escaping HostKeyValidator) async throws {
        connection = try await SSHConnection.establish(
            host: host, credential: credential, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: .default, hooks: ConnectHooks())
    }

    package func open(_ command: String) async throws -> Channel {
        let handler = SessionHandler(sink: nil)
        let channel = try await connection.openSession(handler)
        do {
            try await channel.pipeline.addHandler(ExecWriter()).get()
            let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
            guard try await handler.request(request, on: channel).get() else {
                throw TransportError.connectFailed("SSH refused the remote command.")
            }
            return channel
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    package func close() { connection.close() }
    deinit { close() }
}

private final class ExecWriter: ChannelOutboundHandler, Sendable {
    typealias OutboundIn = IOData
    typealias OutboundOut = SSHChannelData

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let packet = SSHChannelData(type: .channel, data: unwrapOutboundIn(data))
        context.write(wrapOutboundOut(packet), promise: promise)
    }
}
