import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import ClackTransport

/// One forward's state, for showing beside its rule.
public struct ForwardStatus: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        /// Binding the local port.
        case starting
        /// Accepting connections on 127.0.0.1:`rule.localPort`.
        case listening
        /// Not listening, and why (port in use, not allowed, ...). The session is fine.
        case failed(String)
        /// The SSH connection is gone (or `stop()`); nothing listens any more.
        case stopped
    }

    public var rule: PortForward
    public var state: State
    /// Connections being relayed now.
    public var activeConnections: Int
    /// Connections accepted since the forward started.
    public var totalConnections: Int
    /// Why the most recent connection could not be relayed (the server refused to
    /// forward it, the destination refused it...). The listener itself keeps going.
    public var lastError: String?

    public var id: UUID { rule.id }

    public init(rule: PortForward, state: State, activeConnections: Int = 0, totalConnections: Int = 0, lastError: String? = nil) {
        self.rule = rule
        self.state = state
        self.activeConnections = activeConnections
        self.totalConnections = totalConnections
        self.lastError = lastError
    }
}

/// Local (ssh -L) and dynamic (ssh -D, SOCKS5) port forwards over one live SSH
/// connection. Listens on 127.0.0.1 only, never on other interfaces; each accepted
/// connection is relayed through its own `direct-tcpip` channel, both ways, with
/// half-close and flow control (a slow side holds the other back instead of buffering).
///
/// A rule whose port can't be bound fails on its own (`ForwardStatus.State.failed`);
/// the others and the session carry on. Everything stops when the connection closes.
///
/// iOS: listening sockets can be reclaimed while the app is suspended. After coming
/// back, call `refresh(rebindAll: true)` to listen again on every rule (connections
/// already being relayed are not touched).
public final class SSHPortForwarder: @unchecked Sendable {
    private let connection: SSHConnection
    private let loop: EventLoop
    // Confined to `loop`.
    private var listeners: [Listener] = []
    private var stopped = false
    // Read from anywhere.
    private let lock = NSLock()
    private var snapshot: [ForwardStatus] = []
    private var observers: [UUID: AsyncStream<[ForwardStatus]>.Continuation] = [:]

    /// The rules' current states, in rule order.
    public var statuses: [ForwardStatus] { lock.withLock { snapshot } }

    private init(connection: SSHConnection, rules: [PortForward]) {
        self.connection = connection
        self.loop = connection.channel.eventLoop
        self.listeners = rules.map(Listener.init)
        self.snapshot = listeners.map(\.status)
    }

    /// Binds every rule (results per rule), then returns. Stops by itself when the
    /// connection closes.
    static func start(on connection: SSHConnection, rules: [PortForward]) async -> SSHPortForwarder {
        let forwarder = SSHPortForwarder(connection: connection, rules: rules)
        let loop = forwarder.loop
        try? await loop.flatSubmit {
            EventLoopFuture.andAllComplete(forwarder.listeners.map(forwarder.bind), on: loop)
        }.get()
        connection.channel.closeFuture.whenComplete { _ in forwarder.stopOnLoop() }
        return forwarder
    }

    /// Every change, starting with the current states; finishes once stopped. Any
    /// number of these may be open.
    public func updates() -> AsyncStream<[ForwardStatus]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [ForwardStatus].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let (current, done): ([ForwardStatus], Bool) = lock.withLock {
            let done = snapshot.allSatisfy { $0.state == .stopped } && !snapshot.isEmpty
            if !done { observers[id] = continuation }
            return (snapshot, done)
        }
        continuation.yield(current)
        if done { continuation.finish() }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.observers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Binds again every rule that isn't listening (or, with `rebindAll`, every rule:
    /// after the app was suspended a socket may look fine and be dead). Returns once
    /// each bind has succeeded or failed. Does nothing once stopped.
    public func refresh(rebindAll: Bool = false) async {
        let loop = self.loop
        try? await loop.flatSubmit { [self] () -> EventLoopFuture<Void> in
            guard !stopped, connection.channel.isActive else { return loop.makeSucceededVoidFuture() }
            let due = listeners.filter { listener in
                guard listener.rule.isUsable else { return false }
                if rebindAll { return true }
                return !(listener.server?.isActive ?? false)
            }
            let closing = due.compactMap { listener -> EventLoopFuture<Void>? in
                guard let server = listener.server else { return nil }
                listener.server = nil  // replaced on purpose: its close is not a failure
                return server.close().recover { _ in }
            }
            return EventLoopFuture.andAllComplete(closing, on: loop).flatMap {
                EventLoopFuture.andAllComplete(due.map(self.bind), on: loop)
            }
        }.get()
    }

    /// Stops listening (relays in progress end with the connection). Idempotent.
    public func stop() async {
        try? await loop.submit { [self] in stopOnLoop() }.get()
    }

    // MARK: Listening

    private final class Listener {
        let rule: PortForward
        var server: Channel?
        var status: ForwardStatus

        init(_ rule: PortForward) {
            self.rule = rule
            self.status = ForwardStatus(rule: rule, state: rule.isUsable ? .starting : .failed(rule.unusableReason))
        }
    }

    private func bind(_ listener: Listener) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard listener.rule.isUsable else { return loop.makeSucceededVoidFuture() }
        listener.status.state = .starting
        publish()
        let rule = listener.rule
        return ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .childChannelInitializer { [weak self, weak listener] child in
                guard let self, let listener else { return child.close() }
                return self.accept(child, on: listener)
            }
            // Loopback only: nothing else on the network may use a forward.
            .bind(host: "127.0.0.1", port: rule.localPort)
            .map { [self] server in
                guard !stopped else {
                    server.close(promise: nil)
                    return
                }
                listener.server = server
                listener.status.state = .listening
                publish()
                server.closeFuture.whenComplete { [weak self] _ in
                    guard let self, listener.server === server, !self.stopped else { return }
                    listener.server = nil
                    listener.status.state = .failed("The listener closed (iOS can do this while Clack is in the background). It starts again when Clack comes back.")
                    self.publish()
                }
            }
            .recover { [self] error in
                listener.status.state = .failed(Self.bindFailure(error, port: rule.localPort))
                publish()
            }
    }

    static func bindFailure(_ error: Error, port: Int) -> String {
        if let io = error as? IOError {
            switch io.errnoCode {
            case EADDRINUSE: return "Port \(port) is already in use on this device (another app, or another forward)."
            case EACCES: return "Port \(port) needs privileges this app doesn't have. Use a port above 1023."
            case EADDRNOTAVAIL: return "Can't listen on 127.0.0.1 port \(port) right now."
            default: break
            }
        }
        return "Can't listen on port \(port): \(ErrorText.describe(error))."
    }

    private func stopOnLoop() {
        loop.preconditionInEventLoop()
        guard !stopped else { return }
        stopped = true
        for listener in listeners {
            listener.server?.close(promise: nil)
            listener.server = nil
            listener.status.state = .stopped
        }
        publish(finish: true)
    }

    private func publish(finish: Bool = false) {
        let statuses = listeners.map(\.status)
        let targets: [AsyncStream<[ForwardStatus]>.Continuation] = lock.withLock {
            snapshot = statuses
            let targets = Array(observers.values)
            if finish { observers.removeAll() }
            return targets
        }
        for target in targets {
            target.yield(statuses)
            if finish { target.finish() }
        }
    }

    // MARK: Relaying

    private func accept(_ child: Channel, on listener: Listener) -> EventLoopFuture<Void> {
        loop.preconditionInEventLoop()
        guard !stopped, connection.channel.isActive else { return child.close() }
        listener.status.activeConnections += 1
        listener.status.totalConnections += 1
        publish()
        child.closeFuture.whenComplete { [weak self, weak listener] _ in
            guard let self, let listener else { return }
            listener.status.activeConnections -= 1
            self.publish()
        }
        let rule = listener.rule
        return child.eventLoop.makeCompletedFuture {
            switch rule.kind {
            case .local:
                let tcp = RelayHandler<ByteBuffer>.tcp()
                try child.pipeline.syncOperations.addHandler(tcp)
                self.openRelay(to: rule.destinationHost, port: rule.destinationPort, from: child).whenComplete { result in
                    switch result {
                    case .success(let ssh):
                        RelayPair.join(tcp, ssh)
                    case .failure(let error):
                        self.relayFailed(listener, error: error, host: rule.destinationHost, port: rule.destinationPort)
                        child.close(promise: nil)
                    }
                }
            case .dynamic:
                let socks = SOCKS5Handler { [weak self, weak listener] host, port in
                    guard let self else { return child.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                    return self.openRelay(to: host, port: port, from: child).flatMapErrorThrowing { error in
                        if let listener { self.relayFailed(listener, error: error, host: host, port: port) }
                        throw error
                    }
                }
                try child.pipeline.syncOperations.addHandler(socks)
            }
        }
    }

    private func relayFailed(_ listener: Listener, error: Error, host: String, port: Int) {
        loop.preconditionInEventLoop()
        listener.status.lastError = Self.relayFailure(error, host: host, port: port)
        publish()
    }

    static func relayFailure(_ error: Error, host: String, port: Int) -> String {
        let target = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        if let refusal = ChannelOpenRefusal(error) {
            return "The server would not forward to \(target): \(refusal.explanation)."
        }
        return "Couldn't forward to \(target): \(ErrorText.describe(error))."
    }

    /// A `direct-tcpip` channel to host:port with a relay handler on it, active.
    private func openRelay(to host: String, port: Int, from client: Channel) -> EventLoopFuture<RelayHandler<SSHChannelData>> {
        let originator = client.remoteAddress ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))!
        let relay = RelayHandler<SSHChannelData>.ssh()
        return connection.openDirectTCPIP(host: host, port: port, originator: originator) { channel in
            channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMapThrowing {
                try channel.pipeline.syncOperations.addHandler(relay)
            }
        }.map { _ in relay }
    }
}

extension SSHConnection {
    /// Opens a `direct-tcpip` channel to host:port; `initialize` runs on it first.
    /// Succeeds once the server has connected it.
    func openDirectTCPIP(host: String, port: Int, originator: SocketAddress,
                         initialize: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) -> EventLoopFuture<Channel> {
        let parent = channel
        let promise = parent.eventLoop.makePromise(of: Channel.self)
        guard (1...65535).contains(port) else {
            promise.fail(TransportError.connectFailed("Port \(port) is not a TCP port."))
            return promise.futureResult
        }
        let type = SSHChannelType.directTCPIP(.init(targetHost: host, targetPort: port, originatorAddress: originator))
        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: type) { child, _ in initialize(child) }
            } catch {
                promise.fail(error)
            }
        }
        return promise.futureResult
    }
}

extension PortForward {
    /// Ports in range and, for a local forward, a destination.
    var isUsable: Bool { unusableReason.isEmpty }

    var unusableReason: String {
        guard (1...65535).contains(localPort) else { return "Local port \(localPort) is not a TCP port." }
        if kind == .local {
            if destinationHost.trimmingCharacters(in: .whitespaces).isEmpty { return "No destination host." }
            guard (1...65535).contains(destinationPort) else { return "Destination port \(destinationPort) is not a TCP port." }
        }
        return ""
    }
}

// MARK: - Relay handlers

/// One side of a relay, as the other side sees it. Both sides are on one event loop.
protocol RelayPeer: AnyObject {
    func peerWrite(_ buffer: ByteBuffer)
    func peerFlush()
    /// The other side will send no more: half-close this side's output after what's queued.
    func peerEndOfInput()
    /// The other side is gone: close this side after what's queued.
    func peerClosed()
    /// Whether this side can take more writes now.
    var peerWritable: Bool { get }
    /// This side's writability changed: the other side may read again.
    func peerWritabilityChanged()
}

enum RelayPair {
    static func join<A, B>(_ a: RelayHandler<A>, _ b: RelayHandler<B>) {
        a.attach(b)
        b.attach(a)
    }
}

/// Relays bytes between its channel and a partner on another channel (a TCP
/// connection and the SSH channel it's forwarded through). Reads are held while the
/// partner can't take more, so a slow side holds the fast one back. Until joined, it
/// reads nothing; bytes already read wait for the partner.
final class RelayHandler<Wire>: ChannelDuplexHandler, RelayPeer {
    typealias InboundIn = Wire
    typealias InboundOut = Never
    typealias OutboundIn = Never
    typealias OutboundOut = Wire

    private let unwrap: (Wire) -> ByteBuffer?
    private let wrap: (ByteBuffer) -> Wire
    private var partner: RelayPeer?
    private var context: ChannelHandlerContext?
    private var readPending = false
    private var waiting: [ByteBuffer] = []
    private var waitingEOF = false
    private var lastWrite: EventLoopFuture<Void>?
    private var outputClosed = false
    private var closing = false

    init(unwrap: @escaping (Wire) -> ByteBuffer?, wrap: @escaping (ByteBuffer) -> Wire) {
        self.unwrap = unwrap
        self.wrap = wrap
    }

    static func tcp() -> RelayHandler<ByteBuffer> where Wire == ByteBuffer {
        RelayHandler<ByteBuffer>(unwrap: { $0 }, wrap: { $0 })
    }

    static func ssh() -> RelayHandler<SSHChannelData> where Wire == SSHChannelData {
        RelayHandler<SSHChannelData>(
            unwrap: { message in
                guard case .channel = message.type, case .byteBuffer(let buffer) = message.data else { return nil }
                return buffer
            },
            wrap: { SSHChannelData(type: .channel, data: .byteBuffer($0)) })
    }

    func attach(_ partner: RelayPeer) {
        self.partner = partner
        for buffer in waiting { partner.peerWrite(buffer) }
        if !waiting.isEmpty { partner.peerFlush() }
        waiting.removeAll()
        if waitingEOF { partner.peerEndOfInput() }
        if context?.channel.isActive == false {
            partner.peerClosed()
            self.partner = nil
            return
        }
        resumeReadingIfAllowed()
    }

    // MARK: Inbound

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let buffer = unwrap(unwrapInboundIn(data)) else { return }
        if let partner { partner.peerWrite(buffer) } else { waiting.append(buffer) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.peerFlush()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            if let partner { partner.peerEndOfInput() } else { waitingEOF = true }
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let partner = self.partner
        self.partner = nil
        partner?.peerClosed()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        partner?.peerWritabilityChanged()
        context.fireChannelWritabilityChanged()
    }

    // MARK: Outbound

    func read(context: ChannelHandlerContext) {
        if let partner, partner.peerWritable {
            context.read()
        } else {
            readPending = true
        }
    }

    private func resumeReadingIfAllowed() {
        guard readPending, let context, let partner, partner.peerWritable else { return }
        readPending = false
        context.read()
    }

    // MARK: RelayPeer

    func peerWrite(_ buffer: ByteBuffer) {
        guard let context, !outputClosed, !closing else { return }
        let promise = context.eventLoop.makePromise(of: Void.self)
        context.write(wrapOutboundOut(wrap(buffer)), promise: promise)
        lastWrite = promise.futureResult
    }

    func peerFlush() {
        context?.flush()
    }

    func peerEndOfInput() {
        guard let context, !outputClosed, !closing else { return }
        outputClosed = true
        context.flush()
        afterWrites(context) { context.close(mode: .output, promise: nil) }
    }

    func peerClosed() {
        guard let context, !closing else { return }
        closing = true
        context.flush()
        afterWrites(context) { context.close(promise: nil) }
    }

    var peerWritable: Bool { context?.channel.isWritable ?? false }

    func peerWritabilityChanged() {
        resumeReadingIfAllowed()
    }

    private func afterWrites(_ context: ChannelHandlerContext, _ action: @escaping () -> Void) {
        if let lastWrite {
            lastWrite.whenComplete { _ in action() }
        } else {
            action()
        }
    }
}

// MARK: - SOCKS5

/// SOCKS5 (RFC 1928) as a dynamic forward needs it: no authentication, CONNECT only,
/// IPv4, IPv6 and domain-name destinations. Pure, so each case is unit-tested.
public enum SOCKS5 {
    public enum Parse<Value: Equatable>: Equatable {
        case needMore
        case done(Value, consumed: Int)
        case invalid(String)
    }

    public struct Request: Equatable, Sendable {
        public var command: UInt8
        /// An IP literal (no brackets) or a domain name.
        public var host: String
        public var port: Int
    }

    /// RFC 1928 §6 reply codes.
    public enum Reply: UInt8, Sendable {
        case succeeded = 0
        case generalFailure = 1
        case notAllowed = 2
        case networkUnreachable = 3
        case hostUnreachable = 4
        case connectionRefused = 5
        case commandNotSupported = 7
        case addressTypeNotSupported = 8
    }

    public static let version: UInt8 = 5
    public static let noAuthentication: UInt8 = 0
    public static let noAcceptableMethods: UInt8 = 0xFF
    public static let connect: UInt8 = 1

    /// VER NMETHODS METHODS...: the offered methods.
    public static func parseGreeting(_ bytes: [UInt8]) -> Parse<[UInt8]> {
        guard bytes.count >= 2 else { return .needMore }
        guard bytes[0] == version else { return .invalid("not SOCKS5 (version \(bytes[0]))") }
        let count = Int(bytes[1])
        guard count > 0 else { return .invalid("no authentication methods offered") }
        guard bytes.count >= 2 + count else { return .needMore }
        return .done(Array(bytes[2..<(2 + count)]), consumed: 2 + count)
    }

    /// The method reply: no authentication if offered, else "none acceptable".
    public static func methodReply(for offered: [UInt8]) -> [UInt8] {
        [version, offered.contains(noAuthentication) ? noAuthentication : noAcceptableMethods]
    }

    /// VER CMD RSV ATYP DST.ADDR DST.PORT. `.invalid` for an address type this doesn't
    /// know (reply `.addressTypeNotSupported`).
    public static func parseRequest(_ bytes: [UInt8]) -> Parse<Request> {
        guard bytes.count >= 4 else { return .needMore }
        guard bytes[0] == version else { return .invalid("not SOCKS5 (version \(bytes[0]))") }
        let command = bytes[1]
        let host: String
        var offset: Int
        switch bytes[3] {
        case 1:
            guard bytes.count >= 4 + 4 + 2 else { return .needMore }
            host = bytes[4..<8].map(String.init).joined(separator: ".")
            offset = 8
        case 3:
            guard bytes.count >= 5 else { return .needMore }
            let length = Int(bytes[4])
            guard length > 0 else { return .invalid("empty domain name") }
            guard bytes.count >= 5 + length + 2 else { return .needMore }
            let name = bytes[5..<(5 + length)]
            guard !name.contains(0), let text = String(bytes: name, encoding: .utf8) else { return .invalid("unreadable domain name") }
            host = text
            offset = 5 + length
        case 4:
            guard bytes.count >= 4 + 16 + 2 else { return .needMore }
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { raw in
                for i in 0..<16 { raw[i] = bytes[4 + i] }
            }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return .invalid("bad IPv6 address") }
            host = String(cString: text)
            offset = 20
        default:
            return .invalid("address type \(bytes[3]) not supported")
        }
        let port = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
        offset += 2
        return .done(Request(command: command, host: host, port: port), consumed: offset)
    }

    /// A reply with a zero IPv4 bound address (clients don't use it for CONNECT).
    public static func reply(_ code: Reply) -> [UInt8] {
        [version, code.rawValue, 0, 1, 0, 0, 0, 0, 0, 0]
    }

    /// The reply for a destination the server would not reach.
    static func reply(for error: Error) -> Reply {
        guard let refusal = ChannelOpenRefusal(error) else { return .generalFailure }
        switch refusal.code {
        case 1: return .notAllowed
        case 2: return refusal.text.localizedCaseInsensitiveContains("refused") ? .connectionRefused : .hostUnreachable
        default: return .generalFailure
        }
    }
}

/// Runs the SOCKS5 handshake on an accepted connection, then relays (staying in the
/// pipeline as a pass-through).
final class SOCKS5Handler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    typealias Connect = (_ host: String, _ port: Int) -> EventLoopFuture<RelayHandler<SSHChannelData>>

    private enum Phase { case greeting, request, connecting, relaying, failed }
    private var phase = Phase.greeting
    private var pending: [UInt8] = []
    private let connect: Connect

    init(connect: @escaping Connect) {
        self.connect = connect
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        switch phase {
        case .relaying:
            context.fireChannelRead(data)
        case .greeting, .request:
            pending += buffer.readableBytesView
            advance(context)
        case .connecting:
            pending += buffer.readableBytesView
        case .failed:
            break
        }
    }

    func read(context: ChannelHandlerContext) {
        // Hold the client while the server connects; the relay paces reads after that.
        if phase != .connecting { context.read() }
    }

    private func advance(_ context: ChannelHandlerContext) {
        if phase == .greeting {
            switch SOCKS5.parseGreeting(pending) {
            case .needMore: return
            case .invalid: return fail(context, reply: nil)
            case .done(let methods, let consumed):
                pending.removeFirst(consumed)
                let reply = SOCKS5.methodReply(for: methods)
                context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: reply)), promise: nil)
                guard reply[1] == SOCKS5.noAuthentication else { return fail(context, reply: nil) }
                phase = .request
            }
        }
        guard phase == .request else { return }
        switch SOCKS5.parseRequest(pending) {
        case .needMore: return
        case .invalid: return fail(context, reply: .addressTypeNotSupported)
        case .done(let request, let consumed):
            pending.removeFirst(consumed)
            guard request.command == SOCKS5.connect else { return fail(context, reply: .commandNotSupported) }
            phase = .connecting
            connect(request.host, request.port).whenComplete { [self] result in
                switch result {
                case .success(let ssh):
                    phase = .relaying
                    context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: SOCKS5.reply(.succeeded))), promise: nil)
                    let tcp = RelayHandler<ByteBuffer>.tcp()
                    do {
                        try context.pipeline.syncOperations.addHandler(tcp, position: .after(self))
                    } catch {
                        context.close(promise: nil)
                        return
                    }
                    RelayPair.join(tcp, ssh)
                    if !pending.isEmpty {
                        // The client sent data right behind its request.
                        context.fireChannelRead(wrapInboundOut(ByteBuffer(bytes: pending)))
                        context.fireChannelReadComplete()
                        pending.removeAll()
                    }
                    context.read()
                case .failure(let error):
                    fail(context, reply: SOCKS5.reply(for: error))
                }
            }
        }
    }

    private func fail(_ context: ChannelHandlerContext, reply: SOCKS5.Reply?) {
        phase = .failed
        if let reply {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: SOCKS5.reply(reply)))).whenComplete { _ in
                context.close(promise: nil)
            }
        } else {
            context.close(promise: nil)
        }
    }
}
extension RelayHandler: @unchecked Sendable {}
