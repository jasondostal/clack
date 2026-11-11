// A `TerminalTransport` over mosh: SSH starts mosh-server, then the session runs over
// encrypted UDP with state synchronisation. MoshClient (MoshClient.swift) is the whole
// protocol engine; this file is the I/O shell around it: one serial queue, sockets,
// a timer, a network path monitor, and the public API.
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
//   not report `.closed(connectionLost)` on silence; we report `.connectivity` and the
//   server's MOSH_SERVER_NETWORK_TMOUT decides when the remote side gives up.
//
// Suspending and resuming (Resume.swift has the reasoning): `suspend()` freezes the
// session and returns a snapshot; the frozen transport never sends again, and dropping it
// sends no shutdown. `resume(...)` continues the session in a new transport, in this
// process or a later one, with no SSH. `close()` (or dropping a live transport) ends it.
//
// Roaming (our design, on the facts in MoshClient.swift): an NWPathMonitor and each
// socket's better-path handler move us to a fresh socket as soon as the path changes
// (interface up/down, wifi <-> cellular); a failed socket is replaced with backoff;
// otherwise mosh's blind 10 s hop rule applies, backing off while the server is silent.
// The previous socket stays open and read for 10 s (at most 2 kept) so replies already
// in flight to it are not lost. UDP goes to the address the SSH login reached when the
// bootstrap could establish it, never to a re-resolved name.

import Foundation
import Network
import ClackSSH
import ClackTransport

/// Mosh-specific connect settings.
public struct MoshConnectOptions: Sendable {
    /// UDP port or range for mosh-server to bind (`mosh-server -p`), e.g. to match a
    /// firewall rule. nil = the server's default (60001...60999).
    public var serverPorts: ClosedRange<UInt16>?
    /// Initial prediction display mode (changeable later with `setPredictionDisplay`).
    public var predictionDisplay: PredictionDisplay
    /// Testing aid: delay every datagram by this many milliseconds in each direction
    /// (on our side only), to feel a slow link to a nearby server. 0 = off.
    public var simulatedOneWayDelay: Int
    /// Start mosh-server over SSH through this jump host (nil = `SSHJumpHost.current`).
    /// Only the SSH bootstrap goes through it: mosh's UDP goes straight from this device
    /// to the server, so the server's UDP port must be reachable directly.
    public var jumpHost: SSHJumpHost?

    public init(serverPorts: ClosedRange<UInt16>? = nil, predictionDisplay: PredictionDisplay = .adaptive,
                simulatedOneWayDelay: Int = 0, jumpHost: SSHJumpHost? = nil) {
        self.serverPorts = serverPorts
        self.predictionDisplay = predictionDisplay
        self.simulatedOneWayDelay = simulatedOneWayDelay
        self.jumpHost = jumpHost
    }
}

public final class MoshTransport: TerminalTransport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    /// Predicted keystrokes to draw over the terminal (latest value only; starts empty).
    /// Server truth keeps arriving unmodified on `events`; this is purely additive. With
    /// the default `.adaptive` display, predictions show while SRTT is above 60 ms (and
    /// until it falls to 40 ms or less) or when a prediction has been pending for 250 ms;
    /// unconfirmed ones are flagged for underlining while SRTT is above 160 ms (until it
    /// falls to 100 ms or less) or one has been pending for 5 s.
    public let predictions: AsyncStream<PredictionOverlay>
    private let overlayContinuation: AsyncStream<PredictionOverlay>.Continuation

    private let queue = DispatchQueue(label: "clack.mosh.transport")
    // Everything below is confined to `queue`.
    private let core: MoshClient
    private let hostname: String
    private let endpoint: MoshEndpoint
    private let linkFactory: LinkFactory
    let connectInfo: MoshConnectInfo
    private var link: DatagramLink?
    private var linkID = 0
    private var retired: [(id: Int, link: DatagramLink, since: UInt64)] = []
    private var timer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var pathSignature: String?
    private var finished = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    /// Datagrams that arrived on a socket we had already moved away from.
    private(set) var datagramsOnRetiredLinks = 0
    private var contactWaiter: CheckedContinuation<Void, Error>?
    private var resumeWaiter: CheckedContinuation<Void, Error>?
    private var finishError: Error?

    static let keepRetiredLinks: UInt64 = 10_000
    static let maxRetiredLinks = 2

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    /// Starts mosh-server over SSH (TERM=xterm-256color, UTF-8 locale; runs
    /// `host.startupCommand` instead of the login shell if set), then connects over UDP.
    /// Returns once the server has answered over UDP.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: MoshConnectOptions = MoshConnectOptions()
    ) async throws -> MoshTransport {
        var seams = ConnectOptions()
        seams.server.udpPorts = options.serverPorts
        seams.predictionDisplay = options.predictionDisplay
        seams.jumpHost = options.jumpHost
        if options.simulatedOneWayDelay > 0 {
            seams.linkFactory = DelayedLink.factory(oneWayMilliseconds: options.simulatedOneWayDelay)
        }
        return try await connect(host: host, credential: credential, size: size, knownHostKey: knownHostKey,
                                 validateHostKey: validateHostKey, options: seams)
    }

    /// Test seams. Not part of the public surface.
    struct ConnectOptions: @unchecked Sendable {
        var server = MoshServerOptions.default
        /// How long to wait for the first authentic UDP reply before giving up.
        var udpResponseTimeout: Double = 15
        var onBootstrap: (@Sendable (MoshConnectInfo) -> Void)?
        var linkFactory: LinkFactory = UDPLink.factory
        var holdOlderStates = true
        var predictionDisplay = PredictionDisplay.adaptive
        var launcher: MoshServerLauncher = MoshBootstrap.launcher
        var jumpHost: SSHJumpHost?
    }

    static func connect(
        host: HostProfile, credential: Credential, size: TerminalSize, knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator, options: ConnectOptions
    ) async throws -> MoshTransport {
        let jump = options.jumpHost ?? SSHJumpHost.current
        let info = try await MoshBootstrap.run(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, options: options.server, launcher: options.launcher,
            jumpHost: jump
        )
        options.onBootstrap?(info)
        guard let key = MoshKey(printable: info.key) else {
            throw TransportError.connectFailed("mosh-server printed an unusable key.")
        }
        let endpoint = MoshEndpoint(host: info.peerAddress ?? host.hostname, port: info.port)
        let core = try MoshClient(key: key, size: size, now: Self.now(), holdOlderStates: options.holdOlderStates)
        core.session.datagramBudget = endpoint.datagramBudget
        let transport = MoshTransport(hostname: host.hostname, endpoint: endpoint, info: info, core: core, options: options)
        do {
            try await transport.waitForContact(timeout: options.udpResponseTimeout)
        } catch {
            await transport.abort()
            if let jump {
                throw TransportError.connectFailed(Self.noUDPThroughJump(jump: jump.name, host: endpoint.host, port: info.port))
            }
            throw TransportError.connectFailed(
                "mosh-server started but never answered on UDP port \(info.port) of \(endpoint.host). Is UDP to that port allowed through the firewall?"
            )
        }
        return transport
    }

    /// The bootstrap worked through the jump host, the UDP never did: the usual reason
    /// is that the server is only reachable through the jump host.
    static func noUDPThroughJump(jump: String, host: String, port: UInt16) -> String {
        "mosh-server started on \(host) (reached through the jump host \(jump)), but its UDP port \(port) never answered. "
            + "Mosh's UDP goes straight from this device to \(host), not through \(jump), so it only works when that port is reachable directly. "
            + "Connect to this host with SSH instead."
    }

    private init(hostname: String, endpoint: MoshEndpoint, info: MoshConnectInfo, core: MoshClient, options: ConnectOptions) {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        (predictions, overlayContinuation) = AsyncStream.makeStream(of: PredictionOverlay.self, bufferingPolicy: .bufferingNewest(1))
        overlayContinuation.yield(.empty)
        self.hostname = hostname
        self.endpoint = endpoint
        self.connectInfo = info
        self.linkFactory = options.linkFactory
        self.core = core
        core.predictionDisplay = options.predictionDisplay
        queue.async { [self] in
            openLink()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.service() }
            timer.resume()
            self.timer = timer
            startPathMonitor()
            perform(core.start(now: Self.now()))
        }
    }

    deinit {
        timer?.cancel()
        pathMonitor?.cancel()
        // Dropped without close(): tell the server to shut down (fire and forget) so it
        // does not linger until its network timeout. Nothing else can be on the queue
        // now: every callback holds us weakly.
        if !finished {
            let datagrams = core.abandon(now: Self.now())
            if let link {
                for (i, datagram) in datagrams.enumerated() {
                    let last = i == datagrams.count - 1
                    link.send(datagram) { if last { link.cancel() } }
                }
                if datagrams.isEmpty { link.cancel() }
            }
            continuation.yield(.closed(nil))
            continuation.finish()
            overlayContinuation.finish()
        } else {
            link?.cancel()
        }
        retired.forEach { $0.link.cancel() }
    }

    // MARK: TerminalTransport

    public func send(_ bytes: Data) async throws {
        try await onQueueThrowing { [self] in
            guard !finished, !core.closing else { throw TransportError.closed }
            perform(core.userInput(bytes, now: Self.now()))
        }
    }

    public func resize(_ size: TerminalSize) async throws {
        try await onQueueThrowing { [self] in
            guard !finished, !core.closing else { throw TransportError.closed }
            perform(core.userResize(size, now: Self.now()))
        }
    }

    /// Asks the server to shut down (which ends the remote shell) and waits for its ack.
    /// Bounded: returns at once if the server has not been heard for 6.5 s (one shutdown
    /// datagram is sent, unacknowledged), otherwise after the ack, mosh's 16 tries, or
    /// 4 x RTO clamped to 1...4 s, whichever comes first.
    public func close() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if finished { c.resume(); return }
                closeWaiters.append(c)
                perform(core.close(now: Self.now()))
            }
        }
    }

    // MARK: Suspend and resume

    /// Freezes the session so a later process can continue it (see Resume.swift): saves its
    /// secret in `store` and returns the rest, for the app to keep in a protected file.
    /// Call it when the app goes to the background (iOS may suspend and then kill it).
    /// After this returns, this transport never sends anything again (no acks, no input, no
    /// shutdown, also not when it is dropped) and its events end with
    /// `.closed(MoshResumeError.suspended)`; the server keeps the session. To go on, also in
    /// this process, create a transport with `resume(snapshot:size:store:)`.
    /// Throws (and leaves the session running) `notResumable` if there is nothing to resume,
    /// `storeFailed` if the secret could not be saved.
    public func suspend(store: MoshResumeStore) async throws -> MoshResumeSnapshot {
        try await onQueueThrowing { [self] in
            guard !finished else { throw MoshResumeError.notResumable("the session has ended") }
            let suspended = try core.suspend(now: Self.now(), hostname: hostname, endpoint: endpoint,
                                             serverPID: connectInfo.serverPID, takenAt: Date())
            do {
                try store.save(suspended.secret)
            } catch {
                core.unsuspend()
                throw MoshResumeError.storeFailed(String(describing: error))
            }
            finish(MoshResumeError.suspended)
            return suspended.snapshot
        }
    }

    /// Continues a suspended session: same server, key and port, no SSH. The app's terminal
    /// (fresh, or one that only ever showed this session) is `size`; the first `.output`
    /// event redraws in it exactly the screen the server believes we hold, then the session
    /// goes on (and asks the server for `size` if it differs). Returns once the server has
    /// answered with a state the snapshot holds.
    ///
    /// Throws `snapshotInvalid` / `snapshotStale` at once if the pair does not belong
    /// together or the session moved on since; `noAnswer` if the server does not answer
    /// within `contactTimeout` seconds (it has exited or timed out, or UDP is blocked);
    /// `serverRejected` if it answers but never with a state we hold; `storeFailed` if `store`
    /// cannot save. After `noAnswer` the same pair may be tried again later.
    public static func resume(snapshot: MoshResumeSnapshot, size: TerminalSize, store: MoshResumeStore,
                              options: MoshConnectOptions = MoshConnectOptions(),
                              contactTimeout: Double = 15) async throws -> MoshTransport {
        var seams = ConnectOptions()
        seams.predictionDisplay = options.predictionDisplay
        if options.simulatedOneWayDelay > 0 {
            seams.linkFactory = DelayedLink.factory(oneWayMilliseconds: options.simulatedOneWayDelay)
        }
        return try await resume(snapshot: snapshot, size: size, store: store, options: seams, contactTimeout: contactTimeout)
    }

    static func resume(snapshot: MoshResumeSnapshot, size: TerminalSize, store: MoshResumeStore,
                       options: ConnectOptions, contactTimeout: Double) async throws -> MoshTransport {
        let secret = try MoshClient.secret(for: snapshot, in: store)
        let endpoint = MoshEndpoint(host: snapshot.host, port: snapshot.port)
        let info = MoshConnectInfo(port: snapshot.port, key: secret.key, serverPID: snapshot.serverPID,
                                   peerAddress: snapshot.host)
        let core = try MoshClient(resuming: secret, snapshot: snapshot, size: size, now: Self.now(), store: store,
                                  contactTimeout: UInt64(max(contactTimeout, 0.1) * 1000))
        let transport = MoshTransport(hostname: snapshot.hostname, endpoint: endpoint, info: info, core: core, options: options)
        try await transport.waitForResume()
        return transport
    }

    private func waitForResume() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if core.resume?.resumed == true { c.resume(); return }
                if finished { c.resume(throwing: finishError ?? TransportError.closed); return }
                resumeWaiter = c
            }
        }
    }

    // MARK: Mosh-specific API

    public func setPredictionDisplay(_ mode: PredictionDisplay) async {
        await onQueue { [self] in
            core.predictionDisplay = mode
            if !finished { perform(core.service(now: Self.now())) }
        }
    }

    /// Moves to a fresh UDP socket now, e.g. when the app returns to the foreground and
    /// the network may have changed underneath it. Harmless if nothing changed.
    public func roam() async {
        await onQueue { [self] in
            if !finished { perform(core.networkPathChanged(now: Self.now())) }
        }
    }

    // MARK: Engine

    private func perform(_ effects: MoshEffects) {
        guard !finished else { return }
        if effects.roam { openLink() }
        for bytes in effects.output { continuation.yield(.output(bytes)) }
        for change in effects.connectivity { continuation.yield(.connectivity(change)) }
        if let overlay = effects.overlay { overlayContinuation.yield(overlay) }
        if effects.finished {
            // Let the final datagrams (an ack of the server's shutdown, or our own) leave
            // before the socket goes away.
            let finalLink = link
            link = nil
            for (i, datagram) in effects.datagrams.enumerated() {
                let last = i == effects.datagrams.count - 1
                finalLink?.send(datagram) { if last { finalLink?.cancel() } }
            }
            if effects.datagrams.isEmpty { finalLink?.cancel() }
            finish(effects.error)
            return
        }
        for datagram in effects.datagrams { link?.send(datagram, completion: nil) }
        if contactWaiter != nil, core.session.heardFromServer, let waiter = contactWaiter {
            contactWaiter = nil
            waiter.resume()
        }
        if resumeWaiter != nil, core.resume?.resumed == true, let waiter = resumeWaiter {
            resumeWaiter = nil
            waiter.resume()
        }
        schedule()
    }

    private func service() {
        guard !finished else { return }
        let now = Self.now()
        while let oldest = retired.first, now - oldest.since > Self.keepRetiredLinks {
            oldest.link.cancel()
            retired.removeFirst()
        }
        perform(core.service(now: now))
    }

    private func schedule() {
        let wait = min(core.waitTime(now: Self.now()), 1000)
        timer?.schedule(deadline: .now() + .milliseconds(Int(max(wait, 1))), leeway: .milliseconds(1))
    }

    private func openLink() {
        if let old = link {
            retired.append((linkID, old, Self.now()))
            while retired.count > Self.maxRetiredLinks { retired.removeFirst().link.cancel() }
        }
        linkID += 1
        let id = linkID
        let events = LinkEvents(
            datagram: { [weak self] data in
                guard let self else { return }
                if id != self.linkID { self.datagramsOnRetiredLinks += 1 }
                self.received(data)
            },
            failed: { [weak self] in
                guard let self, !self.finished, id == self.linkID else { return }
                self.perform(self.core.linkFailed(now: Self.now()))
            },
            betterPath: { [weak self] in
                guard let self, !self.finished, id == self.linkID else { return }
                self.perform(self.core.networkPathChanged(now: Self.now()))
            },
            tooBig: { [weak self] in self?.core.datagramTooBig() }
        )
        link = linkFactory(endpoint, queue, events)
    }

    private func received(_ datagram: Data) {
        guard !finished else { return }
        perform(core.receive(datagram, now: Self.now()))
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in self?.pathUpdated(path) }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func pathUpdated(_ path: NWPath) {
        let signature = "\(path.status)|" + path.availableInterfaces.map { "\($0.name)/\($0.type)" }.joined(separator: ",")
        defer { pathSignature = signature }
        guard let previous = pathSignature, previous != signature, path.status == .satisfied, !finished else { return }
        perform(core.networkPathChanged(now: Self.now()))
    }

    private func finish(_ error: Error?) {
        guard !finished else { return }
        finished = true
        finishError = error
        timer?.cancel()
        pathMonitor?.cancel()
        link?.cancel()
        link = nil
        retired.forEach { $0.link.cancel() }
        retired.removeAll()
        continuation.yield(.closed(error))
        continuation.finish()
        overlayContinuation.finish()
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if let waiter = contactWaiter {
            contactWaiter = nil
            waiter.resume(throwing: TransportError.closed)
        }
        if let waiter = resumeWaiter {
            resumeWaiter = nil
            waiter.resume(throwing: error ?? TransportError.closed)
        }
    }

    private func waitForContact(timeout: Double) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if core.session.heardFromServer { c.resume(); return }
                if finished { c.resume(throwing: TransportError.closed); return }
                contactWaiter = c
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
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

    /// Roaming: continue from a new socket (new local port) now.
    func rebindForTesting() async { await roam() }

    /// As if NWPathMonitor reported a different, satisfied path.
    func simulatePathChangeForTesting() async {
        await onQueue { [self] in if !finished { perform(core.networkPathChanged(now: Self.now())) } }
    }

    /// As if the process were killed now: nothing more is sent (no shutdown, also not when
    /// dropped), sockets close, the event stream ends.
    func killForTesting() async {
        await onQueue { [self] in
            core.killForTesting()
            finish(TransportError.closed)
        }
    }

    /// Runs `body` on the transport's queue (to read queue-confined state).
    func inspect<T>(_ body: @escaping (MoshTransport) -> T) async -> T {
        await onQueue { [self] in body(self) }
    }

    var client: MoshClient { core }
    var remoteSize: (cols: Int, rows: Int)? { core.remoteSize }
    var rebindCount: Int { core.stats.roams }
    var retiredLinkCount: Int { retired.count }
    var peerEndpoint: MoshEndpoint { endpoint }

    var localPort: UInt16? {
        get async { await onQueue { [self] in link?.localPort } }
    }

    var sessionStats: MoshSession.Stats {
        get async { await onQueue { [self] in core.session.stats } }
    }

    var currentSRTT: Double {
        get async { await onQueue { [self] in core.session.srtt } }
    }
}
