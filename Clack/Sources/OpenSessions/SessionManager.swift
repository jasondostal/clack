import ClackRex
import Combine
import Foundation

// Every open session, owned by the app rather than by the screen that shows it.
//
// A session lives here from the moment it is opened until it is ended (End session, Close
// on its ended card, Cancel while connecting). Leaving its screen (Hosts) only takes it off
// screen: the transport, the terminal (screen and scrollback), the typed secret, the OSC 7
// folder and the prediction state all stay with its `SessionController`, and its output
// keeps arriving (SwiftTerm parses it into the buffer without drawing, see TerminalHost).
//
// Opening a host that already has an open session returns to that session (and logs in
// again in place if it had ended); a second session to the same host is asked for
// explicitly ("New session"), and is named "host 2". At most `limit` are open at once.
//
// Background: mosh sessions are suspended by the resume coordinator as before, all of
// them, and restored together after iOS ends the app (`placement` tells it each one's
// position and whether it was on screen). SSH sessions get the short background grace
// iOS gives a background task; when it runs out the app is about to be suspended and an
// SSH connection can't survive that, so they are closed cleanly then (`backgroundGraceEnded`)
// and say so, with Reconnect, rather than sit there looking alive.

/// One open session as the switcher and the hosts screen show it.
struct OpenSessionSummary: Identifiable, Equatable {
    let id: UUID
    let title: String
    let carrier: String
    let endpoint: String?
    let health: LinkHealth.State
    /// "Live", "Needs you: host key", "Closed in the background", ...
    let status: String
    let attention: SessionAttention?
    let isOnScreen: Bool
    let isLive: Bool
    /// The session forwards an agent right now (the menu's key glyph).
    var forwardsAgent = false

    var closeLabel: String {
        guard isLive else { return "Close session" }
        return carrier == "rex" ? "Detach" : "End session"
    }
}

@MainActor
final class SessionManager: ObservableObject {
    static let shared = SessionManager()
    /// Open sessions at most (each keeps a terminal with 10,000 lines of scrollback).
    static let limit = 8

    /// Open sessions, in the order they were opened (the switcher's order).
    @Published private(set) var sessions: [SessionController] = []
    /// The one on screen; nil: the hosts screen.
    @Published private(set) var visibleID: UUID?
    /// The last one that was on screen (the debug "return" hook).
    private(set) var lastVisibleID: UUID?
    /// Which way the last switch went, for the slide.
    private(set) var switchedForward = true

    let resume: ResumeCoordinator
    /// Makes a controller for a target and title (tests replace it).
    var makeController: (SessionTarget, String) -> SessionController
    /// A session got as far as running (each time it does).
    var onRunning: ((SessionController) -> Void)?
    /// A running Rex pane returned to the foreground without a new login.
    var onShowRexPane: ((SessionController, RexPane) -> Void)?
    /// A session that had run was left (Hosts) or ended (the "save this host?" offer).
    var onLeft: ((SessionController) -> Void)?
    private var openedFrom: [UUID: UUID] = [:]
    private var watchers: [UUID: [AnyCancellable]] = [:]

    enum OpenResult: Equatable {
        /// A new session.
        case opened(UUID)
        /// The host already had one open: that one.
        case returned(UUID)
        /// `limit` sessions are open already.
        case full
    }

    init(resume: ResumeCoordinator? = nil,
         makeController: ((SessionTarget, String) -> SessionController)? = nil) {
        let resume = resume ?? .shared
        self.resume = resume
        self.makeController = makeController ?? { target, title in
            SessionController(target: target, title: title, resume: resume)
        }
        resume.placement = { [weak self] session in self?.placement(of: session) }
    }

    var visible: SessionController? { visibleID.flatMap(controller) }

    func controller(_ id: UUID) -> SessionController? { sessions.first { $0.id == id } }

    static let fullMessage = "Clack keeps up to \(limit) sessions open at once. Detach a Rex pane or close a session to open another."

    // MARK: Opening and switching

    /// Opens a session to `target`, or returns to the one already open for that host
    /// (unless `newSession`). A resumed session is always its own. `show`: put it on
    /// screen (otherwise it connects out of sight, at the last terminal size).
    @discardableResult
    func open(_ target: SessionTarget, newSession: Bool = false, show: Bool = true,
              returnTo: RexLocation? = nil) -> OpenResult {
        let isResumed: Bool
        if case .resumed = target { isResumed = true } else { isResumed = false }
        if !newSession, !isResumed, let existing = session(for: target) {
            if case .ended = existing.session.state, existing.session.resumeIssue == nil {
                // Ended (closed in the background, the shell exited): log in again in place.
                existing.reconnect()
            }
            if show { self.show(existing.id) }
            return .returned(existing.id)
        }
        guard sessions.count < Self.limit else { return .full }
        let controller = makeController(target, title(for: target))
        if case .host(let host) = target, host.carrier == .rex {
            controller.rex.returnTo = returnTo
        }
        if newSession, show, let origin = visibleID { openedFrom[controller.id] = origin }
        sessions.append(controller)
        watch(controller)
        if show {
            self.show(controller.id)
        } else {
            controller.setOnScreen(false)
            controller.terminal.layoutOffscreen()
        }
        return .opened(controller.id)
    }

    /// A shortcut and the session menu both start an independent login. Ignore
    /// a second tap on the outgoing bar while its replacement slides in.
    @discardableResult
    func openAnother(from source: SessionController) -> OpenResult? {
        guard visibleID == source.id else { return nil }
        return open(source.target.freshLogin, newSession: true)
    }

    /// The terminal under a picker. The saved last visit may belong to a
    /// different tab, or the user may have entered from Hosts.
    func origin(of controller: SessionController) -> SessionController? {
        openedFrom[controller.id].flatMap { self.controller($0) }
    }

    /// The open session for the target's host: one still going before an ended one,
    /// then the one shown most recently.
    func session(for target: SessionTarget) -> SessionController? {
        sessions.filter { target.canReturn(to: $0.target) }.max { a, b in
            let liveA = Self.isLive(a), liveB = Self.isLive(b)
            if liveA != liveB { return !liveA }
            return a.lastShown < b.lastShown
        }
    }

    /// An already open pane belongs to this app only when the server still
    /// names the same client as its owner. Switch to it without a takeover.
    func openPane(_ pane: RexPane, from target: SessionTarget) -> SessionController? {
        guard let owner = pane.owner else { return nil }
        return sessions.first { candidate in
            guard candidate.target.endpoint == target.endpoint, let live = candidate.session.rexPane else { return false }
            return live.sessionID == pane.sessionID && live.id == pane.id && live.owner == owner
        }
    }

    /// "box", or "box 2", "box 3" for further sessions to the same host (the lowest
    /// number not in use). A resumed session keeps the name it was suspended with.
    func title(for target: SessionTarget) -> String {
        if case .resumed(let record) = target { return record.title }
        let base = target.title
        // The carrier badge distinguishes SSH, Mosh and Rex. Number only
        // additional tabs of that kind, so “Studio 3” isn't its first SSH login.
        let taken = Set(sessions.filter {
            $0.target.hostKey == target.hostKey && $0.target.carrierLabel == target.carrierLabel
        }.map(\.title))
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    func show(_ id: UUID) {
        guard let next = controller(id), visibleID != id else { return }
        if let current = visible {
            current.setOnScreen(false)
            switchedForward = index(of: next.id) ?? 0 > index(of: current.id) ?? 0
        }
        next.setOnScreen(true)
        visibleID = id
        lastVisibleID = id
        if let pane = next.session.rexPane { onShowRexPane?(next, pane) }
    }

    /// Back to the hosts screen; the session on screen keeps running.
    func leave() {
        guard let left = visible else { return }
        left.setOnScreen(false)
        visibleID = nil
        if left.session.hasRun { onLeft?(left) }
    }

    /// The next (or previous) open session, from the one on screen. Doesn't wrap.
    func showNeighbour(forward: Bool) {
        guard let id = visibleID, let index = index(of: id) else { return }
        let next = index + (forward ? 1 : -1)
        guard sessions.indices.contains(next) else { return }
        show(sessions[next].id)
    }

    /// A cancelled second login should land back where it started.
    func cancelOpening(_ controller: SessionController) {
        if visibleID == controller.id, let origin = origin(of: controller) { show(origin.id) }
        end(controller.id)
    }

    /// Ends a session for good and drops it (the hosts screen if it was on screen).
    func end(_ id: UUID) {
        guard let index = index(of: id) else { return }
        let controller = sessions.remove(at: index)
        watchers[id] = nil
        openedFrom[id] = nil
        let didRun = controller.session.hasRun
        if visibleID == id { visibleID = nil }
        if lastVisibleID == id { lastVisibleID = nil }
        controller.setOnScreen(false)
        controller.close()
        if didRun { onLeft?(controller) }
    }

    private func index(of id: UUID) -> Int? { sessions.firstIndex { $0.id == id } }

    // MARK: State for the switcher and the hosts screen

    /// True while the session hasn't ended (ending it is then worth a question).
    static func isLive(_ controller: SessionController) -> Bool {
        if case .ended = controller.session.state { return false }
        return true
    }

    /// Other sessions waiting for the user (the session chip's badge).
    func attentionCount(excluding id: UUID?) -> Int {
        sessions.filter { $0.id != id && $0.visibleAttention != nil }.count
    }

    var summaries: [OpenSessionSummary] { sessions.map(summary) }

    func summary(_ controller: SessionController) -> OpenSessionSummary {
        let name = controller.session.rexPane?.switcherTitle
            ?? controller.rex.previous?.chipTitle(host: controller.title) ?? controller.title
        return OpenSessionSummary(id: controller.id, title: name, carrier: controller.target.carrierLabel,
                                  endpoint: controller.target.endpoint, health: LinkHealth.state(of: controller.session),
                                  status: Self.status(of: controller), attention: controller.visibleAttention,
                                  isOnScreen: controller.id == visibleID, isLive: Self.isLive(controller),
                                  forwardsAgent: controller.agent.isForwarding)
    }

    /// One line on where a session stands, in the user's words.
    static func status(of controller: SessionController) -> String {
        let session = controller.session
        if let attention = controller.attention, attention.isQuestion { return attention.label }
        if controller.closedInBackground != nil, case .ended = session.state {
            return controller.target.carrierLabel == "rex" ? "Detached in the background" : "Closed in the background"
        }
        if let issue = session.resumeIssue { return issue.title }
        let base: String
        switch session.state {
        case .idle, .connecting: base = "Connecting"
        case .running: base = session.stalledSince == nil ? "Live" : "No contact"
        case .suspended: base = "Suspended"
        case .resuming: base = "Reconnecting"
        case .ended(let failure): base = failure == nil ? "Ended" : "Connection failed"
        }
        if let pane = session.rexPane, session.stalledSince == nil {
            let context = pane.switcherContext(host: controller.title)
            let label = session.rexStatus.map { $0.summary + " · " + context } ?? context
            return label + (controller.visibleAttention == .bell ? " · bell rang" : "")
        }
        if controller.attention == .bell { return base + " · bell rang" }
        return base
    }

    /// Asked before a live session is ended (one that is already over closes at once).
    static func endConfirmation(for controller: SessionController, confirm: @escaping () -> Void) -> ConfirmationRequest {
        let message: String
        switch controller.target.login?.host.carrier {
        case .rex?:
            return ConfirmationRequest(title: "Detach from \(controller.title)?",
                                       message: "The Rex shell and its programs will keep running on the server.",
                                       detail: controller.session.rexPane.map { [$0.breadcrumb] } ?? [],
                                       confirmTitle: "Detach", confirmSymbol: "rectangle.portrait.and.arrow.right",
                                       confirm: confirm)
        case .mosh?:
            message = "Ends the mosh session on the server. Programs running in it stop, unless they run inside tmux or screen."
        case .ssh?:
            message = "Closes the connection. Programs running in it stop, unless they run inside tmux or screen on the server."
        case nil:
            message = "Ends the demo session."
        }
        return ConfirmationRequest(title: "End \(controller.title)?", message: message,
                                   detail: controller.target.endpoint.map { [$0] } ?? [],
                                   confirmTitle: "End session", confirmSymbol: "stop.circle", destructive: true,
                                   confirm: confirm)
    }

    // MARK: Background

    /// True while an SSH session is open and connected or connecting: worth asking iOS
    /// for background time so a quick app switch doesn't drop it.
    var needsBackgroundGrace: Bool {
        sessions.contains { controller in
            guard controller.target.diesWhenSuspended else { return false }
            switch controller.session.state {
            case .idle, .connecting, .running: return true
            case .suspended, .resuming, .ended: return false
            }
        }
    }

    /// The background time ran out: iOS is about to suspend the app. Closes every SSH
    /// session (mosh ones are suspended already, the demo needs no network).
    func backgroundGraceEnded(at date: Date = Date()) {
        for controller in sessions { controller.closeForBackground(at: date) }
    }

    /// Where a session is, for the resume coordinator's records.
    func placement(of session: TerminalSession) -> SessionPlacement? {
        guard let index = sessions.firstIndex(where: { $0.session === session }) else { return nil }
        return SessionPlacement(order: index, onScreen: sessions[index].id == visibleID)
    }

    /// At launch: reopens the mosh sessions iOS ended the app under, in their order, the
    /// one that was on screen on screen again (the rest resume out of sight).
    func restore(_ records: [SuspendedSession], showing: UUID?) {
        for record in records {
            open(.resumed(record), show: record.id == showing)
        }
    }

    // MARK: -

    /// Republishes what the switcher and the hosts screen show (not every keystroke's
    /// prediction change), and reports runs.
    private func watch(_ controller: SessionController) {
        let session = controller.session
        let changes: [AnyPublisher<Void, Never>] = [
            session.$state.map { _ in () }.eraseToAnyPublisher(),
            session.$stalledSince.map { _ in () }.eraseToAnyPublisher(),
            session.$rexPane.map { _ in () }.eraseToAnyPublisher(),
            session.$rexStatus.map { _ in () }.eraseToAnyPublisher(),
            session.$resumeIssue.map { _ in () }.eraseToAnyPublisher(),
            controller.$attention.map { _ in () }.eraseToAnyPublisher(),
            controller.$closedInBackground.map { _ in () }.eraseToAnyPublisher(),
            controller.agent.$status.map { _ in () }.eraseToAnyPublisher(),
        ]
        var cancellables = [Publishers.MergeMany(changes).dropFirst(changes.count).sink { [weak self] in
            self?.objectWillChange.send()
        }]
        cancellables.append(session.$state.removeDuplicates().sink { [weak self, weak controller] state in
            guard state == .running, let controller else { return }
            self?.openedFrom[controller.id] = nil
            // After the change lands (the publisher fires before it).
            DispatchQueue.main.async { self?.onRunning?(controller) }
        })
        watchers[controller.id] = cancellables
    }
}
