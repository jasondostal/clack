import ClackSSH
import ClackTransport
import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import os

/// SSH authenticated, but the initial control handshake could not begin.
/// Callers can offer a plain shell without parsing an error string.
public struct RexUnavailable: LocalizedError {
    public var errorDescription: String? {
        "SSH connected. Check that rex is on PATH or in ~/.local/bin, then run ‘rex server start’ on the host."
    }
}

/// Each WebSocket runs inside one exec channel on the same SSH connection.
/// No local listener, remote TCP port, PTY, or shell interpolation of session IDs.
final class RexSocket: Sendable {
    enum Endpoint: Sendable {
        case control, terminal
        var path: String { self == .control ? "/api/control" : "/api/data" }
        var name: String { self == .control ? "rex.control.v1" : "rex.data.terminal.v1" }
        var opcode: WebSocketOpcode { self == .control ? .text : .binary }
    }

    private static let command = """
        if command -v rex >/dev/null 2>&1; then exec rex --autostart=false __internal dial-stdio; \
        else exec "$HOME/.local/bin/rex" --autostart=false __internal dial-stdio; fi
        """
    private static let limit = 4 * 1024 * 1024
    private let channel: Channel
    private let endpoint: Endpoint
    let messages: AsyncMapSequence<AsyncThrowingStream<Data, Error>, Data>

    init(_ connection: SSHExecConnection, _ endpoint: Endpoint) async throws {
        let channel = try await connection.open(Self.command)
        self.channel = channel
        self.endpoint = endpoint
        let (stream, receiver) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(512))
        let backlog = RexBacklog()
        messages = stream.map { message in
            backlog.consumed(message.count)
            return message
        }
        let ready = channel.eventLoop.makePromise(of: Void.self)
        let unavailable: Error = endpoint == .control ? RexUnavailable()
            : TransportError.connectFailed("Rex closed the terminal connection before it opened.")
        channel.closeFuture.whenComplete { _ in
            ready.fail(unavailable)
            receiver.finish(throwing: TransportError.connectionLost("The Rex connection closed."))
        }

        try await channel.eventLoop.submit {
            let pipeline = channel.pipeline.syncOperations
            let reject = RejectedUpgrade()
            let upgrade = NIOWebSocketClientUpgrader(maxFrameSize: Self.limit, automaticErrorHandling: false) { channel, response in
                channel.eventLoop.makeCompletedFuture {
                    guard response.headers["Sec-WebSocket-Protocol"] == [endpoint.name],
                          response.headers["Sec-WebSocket-Extensions"].isEmpty else {
                        ready.fail(TransportError.connectFailed("Incompatible Rex WebSocket protocol."))
                        throw unavailable
                    }
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(NIOWebSocketFrameAggregator(
                        minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 1024, maxAccumulatedFrameSize: Self.limit))
                    try pipeline.addHandler(Receiver(opcode: endpoint.opcode, output: receiver, backlog: backlog))
                    ready.succeed(())
                }
            }
            try pipeline.addHTTPClientHandlers(withClientUpgrade: ([upgrade], { context in
                context.pipeline.removeHandler(reject, promise: nil)
            }))
            try pipeline.addHandler(reject)
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: endpoint.path,
                                       headers: ["Host": "localhost", "Sec-WebSocket-Protocol": endpoint.name])
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
        }.get()
        try await ready.futureResult.get()
    }

    func send(_ data: Data) async throws {
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: endpoint.opcode,
            maskKey: .random(), data: ByteBuffer(bytes: data))).get()
    }
}

private final class RejectedUpgrade: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.close(promise: nil) }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

/// Count bytes as well as messages. A run of large frames must not be
/// allowed to fill the same 512 slots as a burst of small keystroke echoes.
/// NIO reserves on the event loop, the async consumer releases on dequeue.
final class RexBacklog: Sendable {
    private let bytes = OSAllocatedUnfairLock(initialState: 0)
    private let limit: Int

    init(limit: Int = 16 * 1024 * 1024) { self.limit = limit }

    func reserve(_ count: Int) -> Bool {
        bytes.withLock { total in
            guard count <= limit - total else { return false }
            total += count
            return true
        }
    }

    func consumed(_ count: Int) {
        bytes.withLock { $0 -= count }
    }
}

private final class Receiver: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let opcode: WebSocketOpcode
    let output: AsyncThrowingStream<Data, Error>.Continuation

    let backlog: RexBacklog

    init(opcode: WebSocketOpcode, output: AsyncThrowingStream<Data, Error>.Continuation, backlog: RexBacklog) {
        self.opcode = opcode
        self.output = output
        self.backlog = backlog
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
            return errorCaught(context: context, error: TransportError.connectionLost("Invalid Rex frame."))
        }
        switch frame.opcode {
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.data)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .pong: break
        case .connectionClose:
            let normal = frame.data.getInteger(at: frame.data.readerIndex, as: UInt16.self) == 1000
            if normal { output.finish() }
            context.close(promise: nil)
        case opcode:
            if backlog.reserve(frame.data.readableBytes),
               case .enqueued = output.yield(Data(frame.data.readableBytesView)) { return }
            errorCaught(context: context, error: TransportError.connectionLost("Rex output overflowed. Reconnect to refresh the screen."))
        default:
            errorCaught(context: context, error: TransportError.connectionLost("Unexpected Rex message."))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        output.finish(throwing: error)
        context.close(promise: nil)
    }
}
