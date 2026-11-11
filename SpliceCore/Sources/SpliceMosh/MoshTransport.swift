// A `TerminalTransport` over mosh: SSH starts mosh-server, then the session runs over
// encrypted UDP with state synchronisation (see MoshSession.swift for the protocol).
//
// Protocol facts relied on, beyond the other files:
// - The server never queries the client's terminal: host diffs are pure output, so
//   SwiftTerm's replies to them (if any) must not be sent back as user input. The UI
//   only forwards real key input through `send`, so nothing to do here.
// - The reference client always keeps its own terminal in application-cursor-key mode
//   (DECCKM, ESC [ ? 1 h) and the server translates SS3 arrows back to CSI arrows when
//   the remote application has not asked for application mode. We do the same by
//   emitting ESC [ ? 1 h before the first frame, so SwiftTerm sends ESC O A etc.
// - Diffs never switch the client to the alternate screen: the server's emulator tracks
//   alternate-screen use itself and sends whatever redraws the visible screen.
// - A diff may carry a resize: the server's screen size changed (because we asked).
//   The contract has no "remote resized" event; the UI resizes SwiftTerm when it calls
//   `resize`, and the first diff after a size change starts with a full clear and
//   redraw, so the screen converges either way.
// - The session survives network loss indefinitely (that is the point of mosh). We do
//   not report `.closed(connectionLost)` on silence; the server's
//   MOSH_SERVER_NETWORK_TMOUT decides when the remote side gives up.

import Foundation
import SpliceSSH
import SpliceTransport

public final class MoshTransport: TerminalTransport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    private let queue = DispatchQueue(label: "splice.mosh.transport")
    // Everything below is confined to `queue`.
    private let session: MoshSession
    private let hostname: String
    let connectInfo: MoshConnectInfo
    private var link: UDPLink?
    private var linkFailed = false
    private var lastRebind: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private var finished = false
    private var userClosed = false
    private var remoteEnded = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var contactWaiter: CheckedContinuation<Void, Error>?
    private(set) var rebindCount = 0
    private(set) var remoteSize: (cols: Int, rows: Int)?

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    /// Starts mosh-server over SSH (TERM=xterm-256color, UTF-8 locale; runs
    /// `host.startupCommand` instead of the login shell if set), then connects over UDP.
    /// Returns once the server has answered over UDP.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator
    ) async throws -> MoshTransport {
        try await connect(host: host, credential: credential, size: size, knownHostKey: knownHostKey,
                          validateHostKey: validateHostKey, options: ConnectOptions())
    }

    /// Test seams. Not part of the public surface.
    struct ConnectOptions: Sendable {
        var server = MoshServerOptions.default
        /// How long to wait for the first authentic UDP reply before giving up.
        var udpResponseTimeout: Double = 15
        var onBootstrap: (@Sendable (MoshConnectInfo) -> Void)?
    }

    static func connect(
        host: HostProfile, credential: Credential, size: TerminalSize, knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator, options: ConnectOptions
    ) async throws -> MoshTransport {
        let info = try await MoshBootstrap.run(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options.server
        )
        options.onBootstrap?(info)
        guard let key = MoshKey(printable: info.key) else {
            throw TransportError.connectFailed("mosh-server printed an unusable key.")
        }
        let transport = try MoshTransport(hostname: host.hostname, info: info, key: key, size: size)
        do {
            try await transport.waitForContact(timeout: options.udpResponseTimeout)
        } catch {
            await transport.abort()
            throw TransportError.connectFailed(
                "mosh-server started but never answered on UDP port \(info.port) of \(host.hostname). Is UDP to that port allowed through the firewall?"
            )
        }
        return transport
    }

    private init(hostname: String, info: MoshConnectInfo, key: MoshKey, size: TerminalSize) throws {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        self.hostname = hostname
        self.connectInfo = info
        session = try MoshSession(key: key, now: Self.now())
        // Application cursor keys, as the reference client sets on its own terminal.
        continuation.yield(.output(Data("\u{1b}[?1h".utf8)))
        queue.async { [self] in
            session.queueResize(cols: max(size.cols, 1), rows: max(size.rows, 1))
            link = makeLink()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.service() }
            timer.resume()
            self.timer = timer
            service()
        }
    }

    deinit {
        timer?.cancel()
        link?.cancel()
    }

    // MARK: TerminalTransport

    public func send(_ bytes: Data) async throws {
        try await onQueueThrowing { [self] in
            guard !finished, !userClosed else { throw TransportError.closed }
            if bytes.isEmpty { return }
            session.queueKeystrokes(bytes)
            service()
        }
    }

    public func resize(_ size: TerminalSize) async throws {
        try await onQueueThrowing { [self] in
            guard !finished, !userClosed else { throw TransportError.closed }
            session.queueResize(cols: max(size.cols, 1), rows: max(size.rows, 1))
            service()
        }
    }

    /// Asks the server to shut down (which ends the remote shell) and waits for its ack,
    /// or for the shutdown to time out (16 tries / 10 s).
    public func close() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if finished { c.resume(); return }
                closeWaiters.append(c)
                guard !userClosed else { return }
                userClosed = true
                if !session.heardFromServer {
                    finish(nil)
                } else {
                    session.startShutdown(now: Self.now())
                    service()
                }
            }
        }
    }

    // MARK: Engine

    private func makeLink() -> UDPLink {
        UDPLink(host: hostname, port: connectInfo.port, queue: queue,
                onDatagram: { [weak self] data in self?.received(data) },
                onFailure: { [weak self] _ in
                    self?.linkFailed = true
                    self?.service()
                })
    }

    private func received(_ datagram: Data) {
        guard !finished else { return }
        let output = session.receive(datagram, now: Self.now())
        if session.heardFromServer, let waiter = contactWaiter {
            contactWaiter = nil
            waiter.resume()
        }
        for instruction in output.host {
            switch instruction {
            case .hostBytes(let bytes):
                if !bytes.isEmpty { continuation.yield(.output(bytes)) }
            case .resize(let width, let height):
                remoteSize = (Int(width), Int(height))
            case .echoAck:
                break
            }
        }
        if output.remoteShutdown { remoteEnded = true }
        service()
    }

    private func service() {
        guard !finished else { return }
        let now = Self.now()
        let datagrams = session.tick(now: now)
        let endingAfterThis = remoteEnded && session.ackedServerShutdown
        for (i, datagram) in datagrams.enumerated() {
            if endingAfterThis && i == datagrams.count - 1 {
                // Let the final ack leave before the socket goes away.
                link?.send(datagram) { [weak self] in self?.finish(nil) }
            } else {
                link?.send(datagram)
            }
        }
        if endingAfterThis {
            if datagrams.isEmpty { finish(nil) }
            return
        }
        if userClosed && (session.shutdownAcknowledged || session.shutdownTimedOut(now: now)) {
            finish(nil)
            return
        }
        if !userClosed && (session.shouldHopPort(now: now) || (linkFailed && now - lastRebind > 1000)) {
            rebind(now: now)
        }
        let wait = min(session.waitTime(now: now), 1000)
        timer?.schedule(deadline: .now() + .milliseconds(Int(max(wait, 1))), leeway: .milliseconds(1))
    }

    private func rebind(now: UInt64) {
        link?.cancel()
        link = makeLink()
        linkFailed = false
        lastRebind = now
        rebindCount += 1
        session.notePortHop(now: now)
    }

    private func finish(_ error: Error?) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        link?.cancel()
        continuation.yield(.closed(error))
        continuation.finish()
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if let waiter = contactWaiter {
            contactWaiter = nil
            waiter.resume(throwing: TransportError.closed)
        }
    }

    private func waitForContact(timeout: Double) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if session.heardFromServer { c.resume(); return }
                if finished { c.resume(throwing: TransportError.closed); return }
                contactWaiter = c
                queue.asyncAfter(deadline: .now() + timeout) { [self] in
                    if let waiter = contactWaiter {
                        contactWaiter = nil
                        waiter.resume(throwing: TransportError.connectFailed("timeout"))
                    }
                }
            }
        }
    }

    /// Drops everything without a shutdown handshake (used when connect fails).
    private func abort() async {
        await onQueue { [self] in finish(TransportError.closed) }
    }

    private func onQueueThrowing<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            queue.async { c.resume(with: Result { try body() }) }
        }
    }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: body()) } }
    }

    // MARK: Test seams

    /// Roaming: drop the current UDP socket and continue from a new one (new local port).
    func rebindForTesting() async {
        await onQueue { [self] in rebind(now: Self.now()); service() }
    }

    /// Runs `body` on the transport's queue (to read queue-confined state).
    func inspect<T>(_ body: @escaping (MoshTransport) -> T) async -> T {
        await onQueue { [self] in body(self) }
    }

    var localPort: UInt16? {
        get async { await onQueue { [self] in link?.localPort } }
    }

    var sessionStats: MoshSession.Stats {
        get async { await onQueue { [self] in session.stats } }
    }

    var currentSRTT: Double {
        get async { await onQueue { [self] in session.srtt } }
    }
}
