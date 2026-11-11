import ClackSSH
import ClackTransport
import Foundation
import UIKit

/// One forward's state as the panel shows it.
struct ForwardRowState: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case starting
        case listening
        case failed(String)
        case stopped
    }

    var rule: PortForward
    var state: State
    var activeConnections: Int
    var totalConnections: Int
    var lastError: String?

    var id: UUID { rule.id }

    /// "localhost:8080": what to type into a browser or client on this device.
    var address: String { "localhost:\(rule.localPort)" }

    /// An http URL for Safari, for a local forward that's listening.
    var browserURL: URL? {
        guard rule.kind == .local, state == .listening else { return nil }
        return URL(string: "http://localhost:\(rule.localPort)/")
    }

    /// "Listening", "2 open, 7 so far"...
    var stateText: String {
        switch state {
        case .starting: return "Starting"
        case .listening: return "Listening"
        case .failed: return "Not listening"
        case .stopped: return "Stopped"
        }
    }

    var connectionsText: String? {
        guard totalConnections > 0 else { return nil }
        let open = activeConnections == 1 ? "1 open" : "\(activeConnections) open"
        return "\(open), \(totalConnections) so far"
    }

    init(rule: PortForward, state: State, activeConnections: Int = 0, totalConnections: Int = 0, lastError: String? = nil) {
        self.rule = rule
        self.state = state
        self.activeConnections = activeConnections
        self.totalConnections = totalConnections
        self.lastError = lastError
    }

    init(_ status: ForwardStatus) {
        let state: State
        switch status.state {
        case .starting: state = .starting
        case .listening: state = .listening
        case .failed(let reason): state = .failed(reason)
        case .stopped: state = .stopped
        }
        self.init(rule: status.rule, state: state, activeConnections: status.activeConnections,
                  totalConnections: status.totalConnections, lastError: status.lastError)
    }
}

/// Where a live session's forward states come from: the session's `SSHPortForwarder`,
/// or a fake in tests and screenshots.
protocol ForwardStateSource: AnyObject, Sendable {
    /// The current states, then every change; finishes when the forwards stop.
    func rowUpdates() -> AsyncStream<[ForwardRowState]>
    /// Listen again (every rule with `rebindAll`).
    func refresh(rebindAll: Bool) async
}

extension SSHPortForwarder: ForwardStateSource {
    func rowUpdates() -> AsyncStream<[ForwardRowState]> {
        let statuses = updates()
        return AsyncStream { continuation in
            let task = Task {
                for await list in statuses { continuation.yield(list.map(ForwardRowState.init)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The forwards of one live SSH session, observable for the panel.
@MainActor
final class ForwardSession: ObservableObject, Identifiable {
    let id = UUID()
    let hostID: UUID
    let hostName: String
    @Published private(set) var rows: [ForwardRowState]
    /// The session's connection is gone; the rows show their final state.
    @Published private(set) var ended = false
    private let source: ForwardStateSource
    private var watcher: Task<Void, Never>?
    var onEnded: (() -> Void)?

    init(hostID: UUID, hostName: String, rules: [PortForward], source: ForwardStateSource) {
        self.hostID = hostID
        self.hostName = hostName
        self.source = source
        self.rows = rules.map { ForwardRowState(rule: $0, state: .starting) }
        let updates = source.rowUpdates()
        watcher = Task { [weak self] in
            for await rows in updates {
                guard let self else { return }
                self.rows = rows
            }
            self?.finish()
        }
    }

    deinit { watcher?.cancel() }

    /// Listening on every rule that should be.
    var allListening: Bool { !rows.isEmpty && rows.allSatisfy { $0.state == .listening } }
    var listeningCount: Int { rows.filter { $0.state == .listening }.count }
    var activeConnections: Int { rows.reduce(0) { $0 + $1.activeConnections } }

    /// A one-line summary for an indicator: "2 forwards listening", "1 of 2 listening".
    var summary: String {
        if ended { return "Forwards stopped" }
        let total = rows.count
        let listening = listeningCount
        if listening == total { return total == 1 ? "1 forward listening" : "\(total) forwards listening" }
        return "\(listening) of \(total) listening"
    }

    func refresh(rebindAll: Bool) async {
        guard !ended else { return }
        await source.refresh(rebindAll: rebindAll)
    }

    private func finish() {
        guard !ended else { return }
        ended = true
        onEnded?()
    }
}

/// Every live session's forwards, by host. Sessions register when they connect (the
/// SSH carrier in `CarrierConnectors.live`) and drop out when their connection ends.
///
/// iOS suspends the app in the background and listening sockets may be reclaimed
/// then; on returning to the foreground every live session listens again (connections
/// already being relayed are left alone). Nothing here asks for background time.
@MainActor
final class ForwardsRegistry: ObservableObject {
    static let shared = ForwardsRegistry()

    @Published private(set) var sessions: [ForwardSession] = []
    private var wentToBackground = false
    private var observers: [NSObjectProtocol] = []

    init(observeLifecycle: Bool = true) {
        guard observeLifecycle else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wentToBackground = true }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let rebindAll = self.wentToBackground
                self.wentToBackground = false
                Task { await self.refreshAll(rebindAll: rebindAll) }
            }
        })
    }

    func register(_ forwarder: SSHPortForwarder, host: HostProfile) {
        add(ForwardSession(hostID: host.id, hostName: host.displayName, rules: host.forwards, source: forwarder))
    }

    func add(_ session: ForwardSession) {
        session.onEnded = { [weak self, weak session] in
            guard let self, let session else { return }
            self.sessions.removeAll { $0 === session }
        }
        sessions.append(session)
    }

    /// The newest live session to this host, if any.
    func session(for hostID: UUID) -> ForwardSession? {
        sessions.last { $0.hostID == hostID && !$0.ended }
    }

    func refreshAll(rebindAll: Bool) async {
        for session in sessions { await session.refresh(rebindAll: rebindAll) }
    }
}
