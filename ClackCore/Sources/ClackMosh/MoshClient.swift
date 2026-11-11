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
    /// The session is over (cleanly); nothing more will come out.
    var finished = false

    mutating func merge(_ other: MoshEffects) {
        datagrams += other.datagrams
        output += other.output
        connectivity += other.connectivity
        if let o = other.overlay { overlay = o }
        roam = roam || other.roam
        finished = finished || other.finished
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

    init(key: MoshKey, size: TerminalSize, now: UInt64, holdOlderStates: Bool = true,
         wallClock: @escaping () -> Date = Date.init) throws {
        session = try MoshSession(key: key, now: now)
        screens = HostScreens(cols: max(size.cols, 1), rows: max(size.rows, 1), holdOlderStates: holdOlderStates)
        self.wallClock = wallClock
        lastPortChoice = now
        session.queueResize(cols: max(size.cols, 1), rows: max(size.rows, 1))
    }

    /// The first effects: terminal setup bytes and the first datagram.
    func start(now: UInt64) -> MoshEffects {
        var effects = MoshEffects()
        // Application cursor keys, as the reference client sets on its own terminal.
        emit(Data("\u{1b}[?1h".utf8), local: true, into: &effects)
        effects.merge(service(now: now))
        return effects
    }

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
        }
        if output.remoteShutdown { remoteEnded = true }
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
        let datagrams = session.tick(now: now)
        effects.datagrams += datagrams

        if remoteEnded && session.ackedServerShutdown {
            effects.merge(finish())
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
        if overlay.cells == lastOverlay.cells && overlay.cursor == lastOverlay.cursor
            && overlay.afterResizes == lastOverlay.afterResizes { return }
        if overlay.isEmpty { overlay.afterOutput = outputCount }
        lastOverlay = overlay
        effects.overlay = overlay
    }

    private func finish() -> MoshEffects {
        finished = true
        var effects = MoshEffects()
        effects.finished = true
        return effects
    }

    var isStalled: Bool { stalled }
    var currentOverlay: PredictionOverlay { lastOverlay }
}
