import Foundation
import SwiftTerm
import ClackTransport
import XCTest
@testable import ClackMosh

/// Deterministic pseudo-random numbers (SplitMix64), so impaired-link runs repeat exactly.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func chance(_ p: Double) -> Bool { p > 0 && Double(next() % 1_000_000) / 1_000_000 < p }
    mutating func below(_ n: UInt64) -> UInt64 { n == 0 ? 0 : next() % n }
}

/// What the link between client and server does to datagrams.
struct LinkProfile {
    /// One-way delay in ms (RTT = 2x).
    var oneWay: UInt64 = 5
    var lossUp = 0.0
    var lossDown = 0.0
    /// Probability that a datagram is held back by up to `reorderExtra` ms extra, so later
    /// ones overtake it.
    var reorder = 0.0
    var reorderExtra: UInt64 = 0

    static func rtt(_ ms: UInt64, loss: Double = 0) -> LinkProfile {
        LinkProfile(oneWay: ms / 2, lossUp: loss, lossDown: loss)
    }
}

/// The real client core (MoshClient) against FakeMoshServer over a simulated link, on a
/// virtual clock. Also feeds a separate "app" SwiftTerm exactly what the transport
/// would emit on `.output`, to check that the core's mirror and the app agree.
final class VirtualClock: @unchecked Sendable {
    var now: UInt64 = 1_000_000
    var date: Date { Date(timeIntervalSince1970: Double(now) / 1000) }
}

final class SimHarness {
    let clock = VirtualClock()
    var now: UInt64 {
        get { clock.now }
        set { clock.now = newValue }
    }
    /// The user-stream state carrying the most recent input.
    private(set) var lastInputFrame: UInt64 = 0
    let client: MoshClient
    let server: FakeMoshServer
    var link: LinkProfile
    private var rng: SeededRandom
    private var inFlight: [(at: UInt64, order: Int, toServer: Bool, data: Data)] = []
    private var order = 0
    let app: Terminal
    private(set) var overlay = PredictionOverlay.empty
    private(set) var outputEvents = 0
    private(set) var connectivity: [(at: UInt64, change: Connectivity)] = []
    private(set) var roams: [UInt64] = []
    private(set) var finished = false
    private(set) var datagramsLost = 0
    let cols: Int, rows: Int
    /// Called after every step (for invariants).
    var onStep: ((SimHarness) -> Void)?

    init(link: LinkProfile = LinkProfile(), seed: UInt64 = 1, cols: Int = 80, rows: Int = 24,
         holdOlderStates: Bool = true, prediction: PredictionDisplay = .adaptive) throws {
        let key = MoshKey(bytes: (0..<16).map { UInt8(($0 * 7 + 3) & 0xFF) })
        self.link = link
        self.cols = cols
        self.rows = rows
        rng = SeededRandom(seed: seed)
        app = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: cols, rows: rows, scrollback: 100))
        server = try FakeMoshServer(key: key, cols: cols, rows: rows, now: 1_000_000)
        let clock = self.clock
        client = try MoshClient(key: key, size: TerminalSize(cols: cols, rows: rows), now: clock.now,
                                holdOlderStates: holdOlderStates, wallClock: { clock.date })
        client.predictionDisplay = prediction
        apply(client.start(now: now))
    }

    // MARK: Driving

    func type(_ text: String) { send(Data(text.utf8)) }

    func send(_ bytes: Data) {
        lastInputFrame = client.session.nextUserStateNum
        apply(client.userInput(bytes, now: now))
        onStep?(self)
    }

    func resize(cols: Int, rows: Int) {
        app.resize(cols: cols, rows: rows)
        lastInputFrame = client.session.nextUserStateNum
        apply(client.userResize(TerminalSize(cols: cols, rows: rows), now: now))
    }

    func close() { apply(client.close(now: now)) }

    func pathChanged() { apply(client.networkPathChanged(now: now)) }

    /// Runs the simulation for `ms` virtual milliseconds.
    func advance(_ ms: UInt64) { run(until: now + ms) }

    /// Runs until `condition` holds or `limit` ms pass; returns the time it took, or nil.
    @discardableResult
    func advance(until limit: UInt64, _ condition: (SimHarness) -> Bool) -> UInt64? {
        let start = now
        let end = now + limit
        while now < end {
            if condition(self) { return now - start }
            step(maxUntil: end)
        }
        return condition(self) ? now - start : nil
    }

    private func run(until end: UInt64) {
        while now < end { step(maxUntil: end) }
    }

    private func step(maxUntil end: UInt64) {
        var next = end
        let clientWait = client.waitTime(now: now)
        if clientWait != .max { next = min(next, now + max(clientWait, 1)) }
        next = min(next, server.nextWake(now: now))
        if let packet = inFlight.min(by: { ($0.at, $0.order) < ($1.at, $1.order) }) { next = min(next, max(packet.at, now)) }
        now = max(next, now)
        // Deliver what is due, in arrival order.
        let due = inFlight.filter { $0.at <= now }.sorted { ($0.at, $0.order) < ($1.at, $1.order) }
        inFlight.removeAll { $0.at <= now }
        for packet in due {
            if packet.toServer {
                server.receive(packet.data, now: now)
            } else if !finished {
                apply(client.receive(packet.data, now: now))
            }
        }
        if !finished { apply(client.service(now: now)) }
        for datagram in server.tick(now: now) { transmit(datagram, toServer: false) }
        onStep?(self)
    }

    private func transmit(_ datagram: Data, toServer: Bool) {
        if rng.chance(toServer ? link.lossUp : link.lossDown) {
            datagramsLost += 1
            return
        }
        var at = now + link.oneWay
        if rng.chance(link.reorder) { at += 1 + rng.below(max(link.reorderExtra, 1)) }
        order += 1
        inFlight.append((at, order, toServer, datagram))
    }

    private func apply(_ effects: MoshEffects) {
        guard !finished else { return }
        if effects.roam { roams.append(now) }
        for bytes in effects.output {
            app.feed(byteArray: [UInt8](bytes))
            outputEvents += 1
        }
        for change in effects.connectivity { connectivity.append((now, change)) }
        if let overlay = effects.overlay { self.overlay = overlay }
        for datagram in effects.datagrams { transmit(datagram, toServer: true) }
        if effects.finished { finished = true }
    }

    // MARK: Looking

    /// The app's row as truth (no predictions).
    func truthRow(_ row: Int) -> String { Self.rowText(app, row) }

    /// The app's row with the prediction overlay drawn over it.
    func visibleRow(_ row: Int) -> String {
        var chars = Self.rowText(app, row).map(String.init)
        if outputEvents >= overlay.afterOutput {
            for cell in overlay.cells where cell.row == row && cell.col < chars.count { chars[cell.col] = cell.text }
        }
        return chars.joined()
    }

    var truthCursor: (x: Int, y: Int) { app.getCursorLocation() }

    var visibleCursor: (x: Int, y: Int) {
        if let c = overlay.cursor { return (c.col, c.row) }
        return app.getCursorLocation()
    }

    static func rowText(_ t: Terminal, _ row: Int) -> String {
        (0..<t.cols).map { col -> String in
            guard let s = t.getText(col: col, row: row), !s.isEmpty, s != "\u{0}" else { return " " }
            return s
        }.joined()
    }

    static func screenText(_ t: Terminal) -> String {
        (0..<t.rows).map { rowText(t, $0) }.joined(separator: "\n")
    }

    /// The screen the server's program is showing, as an independent SwiftTerm sees it.
    var serverScreen: String { Self.screenText(server.referenceScreen(initialCols: cols, initialRows: rows)) }
    var appScreen: String { Self.screenText(app) }
    var mirrorScreen: String { Self.screenText(client.screens.display) }

    // MARK: Prediction invariants

    /// What is wrong with the overlay the app would draw right now, if anything:
    /// every shown prediction must still be pending (the server has not answered for its
    /// input), on the row the truth cursor is on, over a cell the truth still shows
    /// blank (unless it overwrites an earlier prediction of ours).
    func predictionViolations() -> [String] {
        guard outputEvents >= overlay.afterOutput else { return [] }
        var out: [String] = []
        let cursor = truthCursor
        let echo = client.predictor.echoAck
        let pending = client.predictor.debugCells
        for cell in overlay.cells {
            guard let p = pending.first(where: { $0.row == cell.row && $0.col == cell.col && $0.text == cell.text }) else {
                out.append("t=\(now) shown but not pending: \(cell)")
                continue
            }
            if p.frame <= echo { out.append("t=\(now) shown after the server answered: \(cell) frame \(p.frame) echo ack \(echo)") }
            if cell.row != cursor.y { out.append("t=\(now) shown on row \(cell.row), cursor on \(cursor.y)") }
            let truth = Array(truthRow(cell.row))[cell.col]
            if cell.text != " " && truth != " " && !p.overwrites {
                out.append("t=\(now) \(cell.text.debugDescription) shown over \(String(truth).debugDescription) at \(cell.col),\(cell.row)")
            }
        }
        if let c = overlay.cursor, c.row != cursor.y { out.append("t=\(now) cursor override on row \(c.row), truth row \(cursor.y)") }
        return out
    }

    /// Records invariant violations after every step.
    func watchPredictions() -> ViolationLog {
        let log = ViolationLog()
        onStep = { h in log.items += h.predictionViolations() }
        return log
    }

    final class ViolationLog { var items: [String] = [] }

    /// Waits for everything typed to be echo-acked and the link to go quiet.
    func settle(limit: UInt64 = 30_000) {
        advance(until: limit) { h in
            h.client.predictor.echoAck >= h.lastInputFrame && !h.client.predictor.hasPending
                && h.appScreen == h.serverScreen
        }
        advance(500)
    }
}
