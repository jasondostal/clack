import Foundation
import ClackTransport

// Keeping mosh sessions across iOS suspending and killing the app.
//
// When the app goes to the background, every running session over a resumable carrier
// (mosh) is suspended at once, on screen or not (several can be open: SessionManager):
// its transport freezes (it never sends again), its secret goes to the Keychain and its
// snapshot to a file, with its place among the open sessions. Its terminal stays, frozen.
// Back in the foreground in the same process, each one is resumed into the same terminal
// (the restore output starts with a reset; the scrollback above it stays). After a cold
// launch, every session iOS ended the app under (in the background) is reopened by itself,
// in the order they were open, the one that was on screen on screen again and the rest
// out of sight, because the user never chose to leave them: to them the app should come
// back as it was. A session left behind when the app was being terminated in the
// foreground (swiped away in the app switcher) is listed on the hosts screen but not
// reopened: the user did choose to quit.
//
// Why suspend at once on `.background` rather than keep the session alive in a background
// task first: there is no way to have both. A snapshot can only be taken by freezing the
// transport, and a transport that is still live when iOS suspends or jetsams the process
// leaves nothing to resume (and a server that waits a week for a client that is gone).
// iOS gives a background task a few seconds to ~30 s and may end the process early under
// memory pressure with no callback, so "suspend at the last moment" is a race we would
// sometimes lose. Freezing costs little: the server keeps sending to the frozen client
// for 40 s, then detaches and waits (our network timeout is 7 days); the next resume
// re-attaches it with one round trip, and output produced meanwhile is caught up as one
// state diff. The suspend itself (a Keychain write, a file write) runs inside a short
// background task so iOS doesn't freeze us half-way.
//
// Honest limits:
// - Scrollback is not part of mosh's state: after a cold launch the terminal starts with
//   only the visible screen. (In the same process the scrollback is still there.)
// - Force-quitting from the app switcher leaves a resumable session only if the app was
//   told first: it normally was (it went to the background on the way to the switcher),
//   and `terminating()` tries once more, briefly, if it was still in the foreground.
// - SSH sessions are not resumable; they get a short background grace, then are closed
//   cleanly before iOS suspends the app (SessionManager, SessionBackgroundGrace).
//
// Everything that suspends or resumes runs one at a time, in order (`enqueue`): two
// transports must never continue the same session at once (they would reuse nonces).

/// Where an open session stands among the others (kept with a suspended mosh session).
struct SessionPlacement: Equatable, Sendable {
    /// Its position, 0 first.
    var order: Int
    var onScreen: Bool
}

/// What the coordinator needs to know about a session it looks after.
struct ResumeContext: Equatable, Sendable {
    var host: HostProfile
    var isSavedHost: Bool
    var title: String
}

/// Something to tell the user on the hosts screen.
struct ResumeNotice: Equatable, Identifiable {
    var id = UUID()
    var title: String
    var message: String

    static func lingering(_ title: String) -> ResumeNotice {
        ResumeNotice(title: "Removed from this phone",
                     message: "Clack couldn't reach \(title) to end the session, so it may keep running there for up to a week before the server gives up on it.")
    }
}

@MainActor
final class ResumeCoordinator: ObservableObject {
    static let shared = ResumeCoordinator(storage: ResumeVault.live, engine: MoshResumeEngine(),
                                          contactTimeout: LaunchOptions.resumeTimeout ?? 15)

    /// Stored sessions not on screen (the hosts screen lists them), newest first.
    @Published private(set) var parked: [SuspendedSession] = []
    /// Stored sessions being ended from the hosts screen.
    @Published private(set) var ending: Set<UUID> = []
    @Published var notice: ResumeNotice?

    let storage: ResumeStorage
    let engine: ResumeEngine
    /// How long a resume waits for the server's first answer.
    let contactTimeout: Double
    var now: () -> Date = Date.init
    /// Where a session stands among the open ones (the session manager), kept in its
    /// record so a cold launch restores the set in order, the one on screen on screen.
    var placement: (@MainActor (TerminalSession) -> SessionPlacement?)?

    private final class Entry {
        let key: ObjectIdentifier
        weak var session: TerminalSession?
        let context: ResumeContext
        /// The stored session this terminal is (once suspended or opened from storage).
        var sessionID: UUID?
        /// Its snapshot while suspended (on disk, or only here if the file couldn't be written).
        var record: SuspendedSession?
        /// The user closed it while a resume was in flight; that resume finishes the job.
        var closeRequested = false

        init(session: TerminalSession, context: ResumeContext) {
            key = ObjectIdentifier(session)
            self.session = session
            self.context = context
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var chain: Task<Void, Never>?
    private var loaded = false

    init(storage: ResumeStorage, engine: ResumeEngine, contactTimeout: Double = 15) {
        self.storage = storage
        self.engine = engine
        self.contactTimeout = contactTimeout
    }

    // MARK: Sessions on screen

    /// Looks after a session that will log in (only worth it for a resumable carrier).
    func attach(_ session: TerminalSession, context: ResumeContext) {
        let entry = Entry(session: session, context: context)
        entries[entry.key] = entry
        session.onUserClose = { [weak self, weak entry] state in
            guard let self, let entry else { return }
            self.userClosing(entry, state: state)
        }
        session.onRunEnded = { [weak self, weak entry] _ in
            // Whatever ended the run, nothing of it can be resumed any more.
            guard let self, let entry, let id = entry.sessionID else { return }
            entry.sessionID = nil
            entry.record = nil
            self.storage.forget(id: id)
        }
    }

    /// Opens a stored session in `session` (a fresh terminal): shows its last screen and
    /// resumes it once the terminal has a size.
    func attach(_ session: TerminalSession, context: ResumeContext, resuming record: SuspendedSession) {
        attach(session, context: context)
        guard let entry = entries[ObjectIdentifier(session)] else { return }
        entry.sessionID = record.id
        entry.record = record
        session.prepareToResume(preview: record.preview, suspendedAt: record.suspendedAt)
        refreshParked()
        enqueue { await self.resume(entry, record) }
    }

    /// The failure card's "Try again".
    func retry(_ session: TerminalSession) {
        guard let entry = entries[ObjectIdentifier(session)], let record = entry.record else { return }
        session.prepareToResume(preview: nil, suspendedAt: record.suspendedAt)
        enqueue { await self.resume(entry, record) }
    }

    /// The failure card's "Start fresh" / "Log in again": drops what is stored (the old
    /// session, if it still exists, is left to time out) and logs in again.
    func startFresh(_ session: TerminalSession) {
        guard let entry = entries[ObjectIdentifier(session)] else { return }
        if let id = entry.record?.id ?? entry.sessionID { storage.forget(id: id) }
        entry.record = nil
        entry.sessionID = nil
        session.reconnect()
    }

    /// The failure card's "Hosts": leaves the stored session for later (listed on the
    /// hosts screen) instead of ending it.
    func keepForLater(_ session: TerminalSession) {
        guard let entry = entries.removeValue(forKey: ObjectIdentifier(session)) else { return }
        session.onUserClose = nil
        session.onRunEnded = nil
        if let record = entry.record, storage.record(id: record.id) == nil {
            do { try storage.save(record) } catch { NSLog("Clack: could not keep a suspended session: %@", "\(error)") }
        }
        refreshParked()
    }

    private func userClosing(_ entry: Entry, state: TerminalSession.State) {
        entries.removeValue(forKey: entry.key)
        switch state {
        case .resuming:
            entry.closeRequested = true
        case .running:
            // The session closes its transport for real; nothing stored is of use now.
            if let id = entry.sessionID { storage.forget(id: id) }
        case .idle, .connecting, .suspended, .ended:
            if let record = entry.record {
                // Still alive at the server: resume it to close it properly.
                end(record)
            } else if let id = entry.sessionID {
                storage.forget(id: id)
            }
        }
        refreshParked()
    }

    // MARK: App lifecycle

    /// The app went to the background: suspends every running resumable session and
    /// stores it. Returns once that is done.
    func enteredBackground() async {
        await enqueue { await self.suspendAll() }.value
    }

    /// The app is coming back to the foreground: resumes what was suspended, each in its
    /// own terminal.
    func enteringForeground() {
        enqueue {
            for entry in self.liveEntries() where entry.session?.state == .suspended {
                if let record = entry.record { await self.resume(entry, record) }
            }
        }
    }

    /// The app is being terminated while sessions are still running (it was in the
    /// foreground: e.g. swiped away in the app switcher). Last chance: suspends them
    /// synchronously, within `timeout`, without touching the sessions (the process ends).
    /// They are kept but not reopened by themselves at the next launch.
    func terminating(timeout: TimeInterval = 2) {
        let date = now()
        var jobs: [(transport: ResumableTransport, make: @Sendable (ResumeTicket) -> SuspendedSession)] = []
        for entry in liveEntries() {
            guard let session = entry.session, let transport = session.resumableTransport else { continue }
            let context = entry.context
            let preview = session.screenPreview()
            let placement = self.placement?(session)
            jobs.append((transport, { ticket in
                Self.record(ticket, context: context, preview: preview, at: date, reason: .quit, placement: placement)
            }))
        }
        guard !jobs.isEmpty else { return }
        let storage = self.storage
        let done = DispatchSemaphore(value: 0)
        // UIKit is synchronously waiting for this final save. Give it
        // foreground priority and let each transport freeze independently,
        // so one slow session cannot consume the whole deadline.
        Task.detached(priority: .userInitiated) { [jobs] in
            await withTaskGroup(of: Void.self) { group in
                for job in jobs {
                    group.addTask {
                        guard let ticket = try? await job.transport.suspendForResume() else { return }
                        try? storage.save(job.make(ticket))
                    }
                }
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func suspendAll() async {
        for entry in liveEntries() {
            guard let session = entry.session, session.canSuspend else { continue }
            let preview = session.screenPreview()
            let date = now()
            let ticket: ResumeTicket
            do {
                ticket = try await session.suspend(at: date)
            } catch {
                // Not resumable right now (still starting, ending) or the Keychain refused:
                // it goes on running, and ends with the process if iOS ends it.
                NSLog("Clack: session not suspended: %@", "\(error)")
                continue
            }
            let record = Self.record(ticket, context: entry.context, preview: preview, at: date, reason: .background,
                                     placement: placement?(session))
            entry.sessionID = ticket.sessionID
            entry.record = record
            do {
                try storage.save(record)
            } catch {
                // Still resumable in this process, from memory; lost if iOS ends the app.
                NSLog("Clack: could not store a suspended session: %@", "\(error)")
            }
            if session.state != .suspended {
                // Closed while it was being suspended.
                entries.removeValue(forKey: entry.key)
                end(record)
            }
        }
    }

    private nonisolated static func record(_ ticket: ResumeTicket, context: ResumeContext, preview: ScreenPreview?,
                                           at date: Date, reason: SuspendedSession.Reason,
                                           placement: SessionPlacement? = nil) -> SuspendedSession {
        SuspendedSession(id: ticket.sessionID, host: context.host, isSavedHost: context.isSavedHost, title: context.title,
                         suspendedAt: date, reason: reason, autoResume: reason == .background, preview: preview,
                         snapshot: ticket.snapshot, cols: ticket.cols, rows: ticket.rows,
                         order: placement?.order, wasOnScreen: placement?.onScreen)
    }

    // MARK: Resuming

    private func resume(_ entry: Entry, _ record: SuspendedSession) async {
        if entry.closeRequested {
            // Closed before this resume got its turn: end it properly instead.
            await endNow(record)
            return
        }
        guard let session = entry.session else { return }
        var record = record
        if record.autoResume {
            // Tried once: a session that can't be reached isn't retried at every launch.
            record.autoResume = false
            entry.record = record
            if storage.record(id: record.id) != nil { try? storage.save(record) }
        }
        if session.state != .resuming { session.prepareToResume(preview: nil, suspendedAt: record.suspendedAt) }
        let engine = self.engine, timeout = contactTimeout, snapshot = record.snapshot
        do {
            let outcome = try await session.resume { size in
                try await engine.resume(snapshot: snapshot, size: size, contactTimeout: timeout)
            }
            switch outcome {
            case .running:
                // The snapshot is used up; the running transport keeps the secret current.
                storage.deleteRecord(id: record.id)
                entry.record = nil
            case .closedAfterContact:
                storage.forget(id: record.id)
            case .closedBeforeContact:
                await endNow(record)
            }
        } catch {
            if entry.closeRequested {
                abandon(record, after: error)
            } else {
                failed(entry, session, record, error)
            }
        }
        refreshParked()
    }

    private func failed(_ entry: Entry, _ session: TerminalSession, _ record: SuspendedSession, _ error: Error) {
        let host = record.host.hostname
        let failure = engine.classify(error)
        switch failure {
        case .unreachable, .other:
            break   // kept: it may still be there
        case .ended, .rejected, .stale, .unreadable, .storeFailed:
            storage.forget(id: record.id)
            entry.record = nil
            entry.sessionID = nil
        }
        let issue: ResumeIssue
        switch failure {
        case .unreachable:
            issue = ResumeIssue(kind: .unreachable, title: "Can't reach \(record.title)",
                                message: "No answer from \(host) within \(Int(contactTimeout)) s. The session may still be there: it waits up to a week. Try again once you're on a network that reaches it, or start fresh with a new login (the old session is then left to time out).")
        case .other(let reason):
            issue = ResumeIssue(kind: .unreachable, title: "Can't reach \(record.title)",
                                message: "\(reason)\nThe session may still be there: it waits up to a week. Try again, or start fresh with a new login.")
        case .ended:
            issue = ResumeIssue(kind: .gone, title: "Session ended",
                                message: "The session on \(host) has ended while you were away: its program exited, it was stopped, or it timed out.")
        case .rejected:
            issue = ResumeIssue(kind: .gone, title: "Can't resume",
                                message: "\(host) answered, but no longer has this session as Clack left it: it may have been restarted, or continued from somewhere else.")
        case .stale:
            issue = ResumeIssue(kind: .gone, title: "Can't resume",
                                message: "This copy of the session is out of date: the session was continued after it was saved.")
        case .unreadable:
            issue = ResumeIssue(kind: .gone, title: "Can't resume",
                                message: "The saved session couldn't be read, so it was removed.")
        case .storeFailed:
            issue = ResumeIssue(kind: .gone, title: "Session stopped",
                                message: "Clack couldn't save the session's keys to the Keychain, so it stopped rather than risk them. The session may keep running on \(host) for up to a week.")
        }
        session.showResumeIssue(issue)
    }

    /// A resume the user no longer wanted failed: nothing of it is kept.
    private func abandon(_ record: SuspendedSession, after error: Error) {
        storage.forget(id: record.id)
        switch engine.classify(error) {
        case .unreachable, .other, .storeFailed: notice = .lingering(record.title)
        case .ended, .rejected, .stale, .unreadable: break
        }
    }

    // MARK: Stored sessions (hosts screen)

    /// Reads what is stored (once per process), and deletes secrets left without a
    /// snapshot by a process that died between the two writes.
    func loadStored() {
        guard !loaded else { return }
        loaded = true
        storage.forgetOrphans(inUse: Set(entries.values.compactMap(\.sessionID)))
        refreshParked()
    }

    /// At launch: the stored session to reopen without asking, if any (the newest, when
    /// iOS ended the app in the background while it was open).
    func sessionToReopenAtLaunch() -> SuspendedSession? {
        loadStored()
        guard let newest = parked.first, newest.autoResume else { return nil }
        return newest
    }

    /// At launch, with several sessions open when iOS ended the app: every stored session
    /// marked to reopen by itself, in the order they were open, and the one to put on
    /// screen (the one that was; for older records, which knew of only one session, the
    /// newest). nil `show`: the hosts screen was on screen, so it stays there.
    func sessionsToReopenAtLaunch() -> (records: [SuspendedSession], show: UUID?) {
        loadStored()
        let reopen = parked.filter(\.autoResume)
        guard !reopen.isEmpty else { return ([], nil) }
        // parked is newest first; a stable sort by position keeps that among equals.
        let ordered = reopen.enumerated().sorted { a, b in
            switch (a.element.order, b.element.order) {
            case let (x?, y?): return x != y ? x < y : a.offset < b.offset
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.offset < b.offset
            }
        }.map(\.element)
        let knowsPlacement = reopen.contains { $0.wasOnScreen != nil }
        let show = knowsPlacement ? reopen.first { $0.wasOnScreen == true }?.id : reopen.first?.id
        return (ordered, show)
    }

    /// Ends a stored session properly: resumes it (headless), closes it, deletes it. If it
    /// can't be reached it is deleted anyway, and the notice says it may linger.
    func end(_ record: SuspendedSession) {
        guard !ending.contains(record.id) else { return }
        ending.insert(record.id)
        enqueue { await self.endNow(record) }
    }

    private func endNow(_ record: SuspendedSession) async {
        defer {
            ending.remove(record.id)
            refreshParked()
        }
        do {
            let transport = try await engine.resume(snapshot: record.snapshot,
                                                    size: TerminalSize(cols: record.cols, rows: record.rows),
                                                    contactTimeout: contactTimeout)
            let drain = Task { for await _ in transport.events {} }
            await transport.close()
            drain.cancel()
            storage.forget(id: record.id)
        } catch {
            abandon(record, after: error)
        }
    }

    // MARK: -

    private func liveEntries() -> [Entry] {
        for (key, entry) in entries where entry.session == nil { entries.removeValue(forKey: key) }
        return Array(entries.values)
    }

    private func refreshParked() {
        let onScreen = Set(entries.values.compactMap { $0.session == nil ? nil : $0.record?.id })
        let stored = storage.records().filter { !onScreen.contains($0.id) }
        if stored != parked { parked = stored }
    }

    /// Runs `operation` after every one enqueued before it.
    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = chain
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        chain = task
        return task
    }

    /// Waits for everything enqueued so far (tests).
    func settle() async {
        await chain?.value
    }
}
