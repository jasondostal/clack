// The whole mosh client minus I/O: the session engine, the host screens, predictions,
// link health, roaming decisions and closing. Datagrams, user input and the clock go
// in; datagrams, terminal bytes, connectivity changes and overlays come out. No
// threads, no sockets, no wall-clock reads except through `wallClock`, so tests drive
// it with a virtual clock against a fake server. `MoshTransport` runs it on one queue.
//
// Protocol and behaviour facts relied on, beyond the other files:
// - The reference client tells the user "Last contact N seconds ago" once nothing has
//   been heard from the server for more than 6.5 s (two of the server's 3 s heartbeats
//   missed). We report `.stalled` on the same threshold and `.live` on the next
//   authentic datagram.
// - The reference client hops to a new local port when no round trip has succeeded
//   for 10 s and it has not hopped in the last 10 s. It keeps old sockets open (and
//   reads from them) for up to 60 s and at most 10 of them, so replies already in
//   flight to an old port are not lost.
// - The server follows the client to whatever source address an authentic, in-sequence
//   datagram comes from, so a new socket only needs to send.
//
// Our own choices, stated where they are made: the backoff for blind port hops and
// failed sockets, the close bound, the stall threshold.

import Foundation
import SwiftTerm
import ClackTransport

struct MoshEffects {
    var datagrams: [Data] = []
    /// Bytes for the app's terminal, one `.output` event each, in order.
    var output: [Data] = []
    var connectivity: [Connectivity] = []
    var overlay: PredictionOverlay?
    /// Open a fresh socket now (keep the old one briefly for replies in flight).
    var roam = false
    /// The session is over; nothing more will come out.
    var finished = false
    /// Why it is over, if not cleanly (a resume that failed).
    var error: MoshResumeError?

    mutating func merge(_ other: MoshEffects) {
        datagrams += other.datagrams
        output += other.output
        connectivity += other.connectivity
        if let o = other.overlay { overlay = o }
        roam = roam || other.roam
        finished = finished || other.finished
        error = error ?? other.error
    }
}

final class MoshClient {
    struct Timing {
        /// Silence after which the link counts as stalled (mosh's "last contact" notice).
        static let stallAfter: UInt64 = 6500
        /// No-round-trip time before a blind port hop (mosh's rule), and how far blind
        /// hops back off while the server stays silent: 10, 20, 40, 60, 60... s.
        static let hopAfterSilence: UInt64 = 10_000
        static let maxHopInterval: UInt64 = 60_000
        /// After a socket fails (no route, interface gone): retry 1, 2, 4... up to 30 s.
        static let firstFailureRetry: UInt64 = 1000
        static let maxFailureRetry: UInt64 = 30_000
        /// close(): how long to wait for the server to ack the shutdown (bounded by
        /// 4 x RTO, so at most 4 s, at least 1 s); 0 when the link is already stalled.
        static let minCloseWait: UInt64 = 1000
        static let maxCloseWait: UInt64 = 4000
    }

    struct Stats {
        var roams = 0
        var blindHops = 0
        var failureRebinds = 0
        var pathRoams = 0
    }

    let session: MoshSession
    let screens: HostScreens
    let predictor = PredictionEngine()
    let key: MoshKey
    /// Identifies the session across resumes (Resume.swift).
    let sessionID: UUID
    private let generation: UInt64
    /// Set when this client continues a suspended session.
    private(set) var resume: ResumeControl?
    /// The newest throwaway_num the server has sent: the newest of our acks it has.
    private(set) var lastThrowaway: UInt64 = 0
    /// A resumed client's window size, sent once the server has answered.
    private var pendingResize: TerminalSize?
    /// The server's first answer to a resume was its shutdown.
    private var endedBeforeResume = false
    private let wallClock: () -> Date
    private(set) var stats = Stats()

    private var outputCount = 0
    /// `userResize` calls taken (see `PredictionOverlay.afterResizes`).
    private var resizesTaken = 0
    private var lastOverlay = PredictionOverlay.empty
    private var stalled = false
    private var lastHeardWall = Date()

    private var lastPortChoice: UInt64
    private var hopInterval = Timing.hopAfterSilence
    private var linkFailedAt: UInt64?
    private var failureRetry = Timing.firstFailureRetry

    private(set) var closing = false
    private var closeDeadline: UInt64 = 0
    private(set) var finished = false
    private var remoteEnded = false
    private(set) var remoteSize: (cols: Int, rows: Int)?

    init(key: MoshKey, size: TerminalSize, now: UInt64, holdOlderStates: Bool = true, sessionID: UUID = UUID(),
         wallClock: @escaping () -> Date = Date.init) throws {
        self.key = key
        self.sessionID = sessionID
        generation = 0
        session = try MoshSession(key: key, now: now)
        screens = HostScreens(cols: max(size.cols, 1), rows: max(size.rows, 1), holdOlderStates: holdOlderStates)
        self.wallClock = wallClock
        lastPortChoice = now
        session.queueResize(cols: max(size.cols, 1), rows: max(size.rows, 1))
    }

    /// The store's secret for `snapshot`, checked against it.
    static func secret(for snapshot: MoshResumeSnapshot, in store: MoshResumeStore) throws -> MoshResumeSecret {
        guard snapshot.version == MoshResumeSnapshot.currentVersion else { throw MoshResumeError.snapshotInvalid("unknown version") }
        let loaded: MoshResumeSecret?
        do { loaded = try store.load(sessionID: snapshot.sessionID) } catch {
            throw MoshResumeError.storeFailed(String(describing: error))
        }
        guard let secret = loaded else { throw MoshResumeError.snapshotInvalid("no secret stored for this session") }
        guard secret.version == MoshResumeSecret.currentVersion, secret.sessionID == snapshot.sessionID else {
            throw MoshResumeError.snapshotInvalid("the stored secret is not this session's")
        }
        guard secret.generation == snapshot.generation else { throw MoshResumeError.snapshotStale }
        return secret
    }

    /// Continues a suspended session (see Resume.swift) in an app terminal of `size`.
    init(resuming secret: MoshResumeSecret, snapshot: MoshResumeSnapshot, size: TerminalSize, now: UInt64,
         store: MoshResumeStore, contactTimeout: UInt64, wallClock: @escaping () -> Date = Date.init) throws {
        guard let key = MoshKey(printable: secret.key) else { throw MoshResumeError.snapshotInvalid("unreadable key") }
        let state: ClientSnapshot
        do { state = try ClientSnapshot.unpacked(snapshot.state) } catch { throw MoshResumeError.snapshotInvalid("unreadable state") }
        self.key = key
        sessionID = secret.sessionID
        generation = secret.generation
        let cols = max(size.cols, 1), rows = max(size.rows, 1)
        session = try MoshSession(key: key, now: now, restoring: state.session, sequenceFloor: secret.sequenceFloor,
                                  userStateFloor: secret.userStateFloor)
        do {
            screens = try HostScreens(restoring: state.screens, cols: cols, rows: rows)
        } catch {
            throw MoshResumeError.snapshotInvalid("inconsistent screens")
        }
        self.wallClock = wallClock
        lastPortChoice = now
        lastThrowaway = state.screens.baseNum
        session.datagramBudget = state.datagramBudget
        let control = ResumeControl(secret: secret, store: store, snapshotNewest: state.screens.newest,
                                    snapshotEvents: session.eventCount, deadline: now + contactTimeout)
        resume = control
        session.sendGate = { control.allow($0) }
        if cols != snapshot.cols || rows != snapshot.rows { pendingResize = TerminalSize(cols: cols, rows: rows) }
        remoteSize = (snapshot.cols, snapshot.rows)
    }

    /// The first effects: terminal setup bytes and the first datagram.
    func start(now: UInt64) -> MoshEffects {
        var effects = MoshEffects()
        if resume != nil {
            // The screen the server believes we hold, in the app's fresh terminal.
            emit(screens.restoreBytes, local: false, into: &effects)
        } else {
            // Application cursor keys, as the reference client sets on its own terminal.
            emit(Data("\u{1b}[?1h".utf8), local: true, into: &effects)
        }
        effects.merge(service(now: now))
        return effects
    }

    /// Freezes the client for a later resume and returns what that needs. From now on it
    /// sends nothing at all, so nothing newer than the snapshot is ever acked or typed.
    func suspend(now: UInt64, hostname: String, endpoint: MoshEndpoint, serverPID: Int?,
                 takenAt: Date) throws -> MoshSuspendedSession {
        guard !finished, !closing, !remoteEnded else { throw MoshResumeError.notResumable("the session is ending") }
        guard session.heardFromServer else { throw MoshResumeError.notResumable("the server has not answered yet") }
        guard screens.holdOlderStates else { throw MoshResumeError.notResumable("only the newest state is held") }
        guard screens.trimmedUpTo < lastThrowaway || screens.trimmedUpTo == 0 else {
            throw MoshResumeError.notResumable("a state the server may diff against was dropped")
        }
        finished = true
        let state = ClientSnapshot(session: session.snapshot(), screens: screens.snapshot(), echoAck: predictor.echoAck,
                                   datagramBudget: session.datagramBudget)
        let reserved = resume?.secret
        let secret = MoshResumeSecret(
            version: MoshResumeSecret.currentVersion, sessionID: sessionID, key: key.printable,
            generation: reserved?.generation ?? generation,
            sequenceFloor: max(state.session.nextSeq, reserved?.sequenceFloor ?? 0),
            userStateFloor: max(state.session.lastUserNum &+ 1, reserved?.userStateFloor ?? 0))
        let size = remoteSize ?? (screens.display.cols, screens.display.rows)
        let snapshot = MoshResumeSnapshot(
            version: MoshResumeSnapshot.currentVersion, sessionID: sessionID, generation: secret.generation,
            takenAt: takenAt, hostname: hostname, host: endpoint.host, port: endpoint.port, serverPID: serverPID,
            cols: size.cols, rows: size.rows, state: try state.packed())
        return MoshSuspendedSession(secret: secret, snapshot: snapshot)
    }

    /// Undoes `suspend` when its snapshot could not be kept (nothing was sent meanwhile).
    func unsuspend() { finished = false }

    /// For tests: the process dies here; nothing more is sent, not even a shutdown.
    func killForTesting() { finished = true }

    var predictionDisplay: PredictionDisplay {
        get { predictor.mode }
        set { predictor.mode = newValue }
    }

    // MARK: Inputs

    func userInput(_ bytes: Data, now: UInt64) -> MoshEffects {
        guard !finished, !closing, !bytes.isEmpty else { return MoshEffects() }
        predictor.userInput(bytes, frame: session.nextUserStateNum, truth: screens.display, now: now)
        session.queueKeystrokes(bytes)
        return service(now: now)
    }

    func userResize(_ size: TerminalSize, now: UInt64) -> MoshEffects {
        guard !finished, !closing else { return MoshEffects() }
        resizesTaken += 1
        let cols = max(size.cols, 1), rows = max(size.rows, 1)
        screens.resizeDisplay(cols: cols, rows: rows)
        predictor.resized(frame: session.nextUserStateNum)
        session.queueResize(cols: cols, rows: rows)
        return service(now: now)
    }

    func receive(_ datagram: Data, now: UInt64) -> MoshEffects {
        guard !finished else { return MoshEffects() }
        var effects = MoshEffects()
        let authenticBefore = session.stats.datagramsReceived
        let output = session.receive(datagram, now: now, holds: { [screens] in screens.holds($0) })
        if session.stats.datagramsReceived > authenticBefore {
            noteContact(now: now, into: &effects)
        }
        if let throwaway = output.throwaway {
            lastThrowaway = max(lastThrowaway, throwaway)
            // The server's acked state is one we never had: another process acked it.
            if let resume, !resume.resumed, throwaway > screens.newest, !screens.holds(throwaway) {
                resume.fail(.serverRejected)
            }
        }
        if let applied = output.applied {
            let bytes = screens.apply(old: applied.oldNum, new: applied.newNum, host: output.host)
            emit(bytes, local: false, into: &effects)
            screens.forget(before: applied.throwaway)
            var echo: UInt64?
            for instruction in output.host {
                switch instruction {
                case .resize(let w, let h): remoteSize = (Int(w), Int(h))
                case .echoAck(let n): echo = n
                case .hostBytes: break
                }
            }
            predictor.hostStateApplied(serverAck: applied.serverAck, echoAck: echo, truth: screens.display, now: now)
            if let resume, !resume.resumed, !output.remoteShutdown {
                resume.resumed = true
                if let size = pendingResize {
                    // Only now: a new event makes the snapshot single-use (Resume.swift).
                    pendingResize = nil
                    predictor.resized(frame: session.nextUserStateNum)
                    session.queueResize(cols: size.cols, rows: size.rows)
                }
            }
        }
        if output.remoteShutdown {
            remoteEnded = true
            // A resume that finds the session over is a failed resume (the ack still goes out).
            if let resume, !resume.resumed { endedBeforeResume = true }
        }
        effects.merge(service(now: now))
        return effects
    }

    /// The network path changed (interface up/down, wifi <-> cellular, wake): move to a
    /// fresh socket now rather than waiting out the silence rules.
    func networkPathChanged(now: UInt64) -> MoshEffects {
        guard !finished, !closing else { return MoshEffects() }
        var effects = MoshEffects()
        stats.pathRoams += 1
        hopInterval = Timing.hopAfterSilence
        failureRetry = Timing.firstFailureRetry
        roam(now: now, into: &effects)
        effects.merge(service(now: now))
        return effects
    }

    /// The current socket failed (e.g. its interface went away).
    func linkFailed(now: UInt64) -> MoshEffects {
        guard !finished else { return MoshEffects() }
        if linkFailedAt == nil { linkFailedAt = now }
        return service(now: now)
    }

    /// The OS refused a datagram as too large: fall back to small datagrams.
    func datagramTooBig() {
        session.datagramBudget = min(session.datagramBudget, MoshSession.fallbackDatagramBudget)
    }

    /// Starts the shutdown handshake. `service` reports `finished` when the server has
    /// acknowledged it, at once if the server is unreachable, or after the close bound.
    func close(now: UInt64) -> MoshEffects {
        guard !finished, !closing else { return MoshEffects() }
        closing = true
        if !session.heardFromServer {
            return finish()
        }
        var effects = MoshEffects()
        if stalled {
            // Nobody is listening: one try, no wait.
            effects.datagrams = session.shutdownDatagrams(now: now)
            effects.merge(finish())
            return effects
        }
        session.startShutdown(now: now)
        closeDeadline = now + min(max(4 * session.rto, Timing.minCloseWait), Timing.maxCloseWait)
        effects.merge(service(now: now))
        return effects
    }

    /// Fire-and-forget shutdown for a transport dropped without close().
    func abandon(now: UInt64) -> [Data] {
        guard !finished, session.heardFromServer else { return [] }
        finished = true
        return session.shutdownDatagrams(now: now)
    }

    // MARK: Timers

    func service(now: UInt64) -> MoshEffects {
        guard !finished else { return MoshEffects() }
        var effects = MoshEffects()
        if let resume {
            if !resume.resumed && !remoteEnded && now >= resume.deadline {
                resume.fail(session.heardFromServer ? .serverRejected : .noAnswer)
            }
            if let failure = resume.failure { return finish(failure) }
        }
        let datagrams = session.tick(now: now)
        effects.datagrams += datagrams
        if let failure = resume?.failure {
            effects.merge(finish(failure))
            return effects
        }

        if remoteEnded && session.ackedServerShutdown {
            effects.merge(finish(endedBeforeResume ? .sessionEnded : nil))
            return effects
        }
        if closing {
            if session.shutdownAcknowledged || now >= closeDeadline || session.shutdownTimedOut(now: now) {
                effects.merge(finish())
            }
            return effects
        }

        // Link health.
        if session.heardFromServer && !stalled && now - session.lastHeard > Timing.stallAfter {
            stalled = true
            effects.connectivity.append(.stalled(since: lastHeardWall))
        }

        // Roaming.
        if let failedAt = linkFailedAt, now - max(failedAt, lastPortChoice) >= failureRetry {
            stats.failureRebinds += 1
            failureRetry = min(failureRetry * 2, Timing.maxFailureRetry)
            roam(now: now, into: &effects)
        } else if now - lastPortChoice > hopInterval && now - session.lastRoundTrip > Timing.hopAfterSilence {
            stats.blindHops += 1
            hopInterval = min(hopInterval * 2, Timing.maxHopInterval)
            roam(now: now, into: &effects)
        }

        // Predictions.
        predictor.updateRTT(srtt: session.srtt)
        predictor.tick(now: now)
        publishOverlay(into: &effects)
        return effects
    }

    /// Milliseconds until `service` has something to do.
    func waitTime(now: UInt64) -> UInt64 {
        guard !finished else { return .max }
        var next = now + session.waitTime(now: now)
        if let resume, !resume.resumed { next = min(next, resume.deadline) }
        if closing {
            next = min(next, closeDeadline)
        } else {
            if session.heardFromServer && !stalled { next = min(next, session.lastHeard + Timing.stallAfter + 1) }
            if let failedAt = linkFailedAt { next = min(next, max(failedAt, lastPortChoice) + failureRetry) }
            next = min(next, max(lastPortChoice + hopInterval, session.lastRoundTrip + Timing.hopAfterSilence) + 1)
            if let deadline = predictor.nextDeadline(now: now) { next = min(next, deadline) }
        }
        return next > now ? next - now : 0
    }

    // MARK: Helpers

    private func noteContact(now: UInt64, into effects: inout MoshEffects) {
        lastHeardWall = wallClock()
        hopInterval = Timing.hopAfterSilence
        failureRetry = Timing.firstFailureRetry
        if stalled && !closing {
            stalled = false
            effects.connectivity.append(.live)
        }
    }

    private func roam(now: UInt64, into effects: inout MoshEffects) {
        effects.roam = true
        stats.roams += 1
        linkFailedAt = nil
        lastPortChoice = now
        session.notePortHop(now: now)
    }

    private func emit(_ bytes: Data, local: Bool, into effects: inout MoshEffects) {
        guard !bytes.isEmpty else { return }
        if local { screens.feedLocal(bytes) }
        outputCount += 1
        effects.output.append(bytes)
    }

    private func publishOverlay(into effects: inout MoshEffects) {
        var overlay = predictor.overlay(truth: screens.display, afterOutput: outputCount)
        overlay.afterResizes = resizesTaken
        if overlay.isEmpty && lastOverlay.isEmpty { return }
        // A non-empty overlay goes out again after every output event, so the one the
        // app holds always names the screen it was computed for.
        if overlay == lastOverlay { return }
        lastOverlay = overlay
        effects.overlay = overlay
    }

    private func finish(_ error: MoshResumeError? = nil) -> MoshEffects {
        finished = true
        var effects = MoshEffects()
        effects.finished = true
        effects.error = error
        return effects
    }

    var isStalled: Bool { stalled }
    var currentOverlay: PredictionOverlay { lastOverlay }
}
