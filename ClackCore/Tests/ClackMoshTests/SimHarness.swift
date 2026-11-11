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
    /// The current client: a new object after each resume (the old one is gone).
    private(set) var client: MoshClient
    let server: FakeMoshServer
    var link: LinkProfile
    private var rng: SeededRandom
    /// Datagrams under way; `address` is the client socket it comes from or goes to.
    private var inFlight: [(at: UInt64, order: Int, toServer: Bool, address: Int, data: Data)] = []
    private var order = 0
    /// The app's terminal (a fresh one after each resume).
    private(set) var app: Terminal
    /// The current client's sockets (a roam opens another; old ones still receive), and
    /// the one it sends from. A killed or suspended client's sockets are gone.
    private var addresses: Set<Int> = [0]
    private var address = 0
    private var nextAddress = 1
    /// Every sequence number any client put on the wire (lost or not), in order.
    private(set) var sentSequenceNumbers: [UInt64] = []
    /// Why the current client ended, if it failed.
    private(set) var failure: MoshResumeError?
    let key: MoshKey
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
        self.key = key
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

    /// Keys the prediction engine has been given (as it splits input), over the whole run.
    private(set) var keysSent = 0
    /// What the server's screen will be after each number of keys (see ScreenOracle).
    var oracle: ScreenOracle?

    /// The last keys sent, for diagnostics.
    private(set) var recentInput: [String] = []

    func send(_ bytes: Data) {
        recentInput.append("\(String(decoding: bytes, as: UTF8.self).debugDescription)@\(client.session.nextUserStateNum)")
        if recentInput.count > 40 { recentInput.removeFirst() }
        lastInputFrame = client.session.nextUserStateNum
        oracle?.type(bytes)
        if client.predictionDisplay != .never { keysSent += PredictionEngine.parse(bytes).count }
        apply(client.userInput(bytes, now: now))
        onStep?(self)
    }

    func resize(cols: Int, rows: Int) {
        app.resize(cols: cols, rows: rows)
        lastInputFrame = client.session.nextUserStateNum
        oracle?.resize(cols: cols, rows: rows)
        if client.predictionDisplay != .never { keysSent += 1 }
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
                server.receive(packet.data, now: now, from: packet.address)
            } else if !finished && addresses.contains(packet.address) {
                apply(client.receive(packet.data, now: now))
            }
        }
        if !finished { apply(client.service(now: now)) }
        for datagram in server.tick(now: now) { transmit(datagram, toServer: false, address: server.clientAddress) }
        onStep?(self)
    }

    private func transmit(_ datagram: Data, toServer: Bool, address: Int) {
        if toServer, let packet = try? server.codec.open(datagram) { sentSequenceNumbers.append(packet.seq) }
        if rng.chance(toServer ? link.lossUp : link.lossDown) {
            datagramsLost += 1
            return
        }
        var at = now + link.oneWay
        if rng.chance(link.reorder) { at += 1 + rng.below(max(link.reorderExtra, 1)) }
        order += 1
        inFlight.append((at, order, toServer, address, datagram))
    }

    private func apply(_ effects: MoshEffects) {
        guard !finished else { return }
        if effects.roam {
            roams.append(now)
            address = nextAddress
            nextAddress += 1
            addresses.insert(address)
        }
        if let error = effects.error { failure = error }
        for bytes in effects.output {
            app.feed(byteArray: [UInt8](bytes))
            outputEvents += 1
        }
        for change in effects.connectivity { connectivity.append((now, change)) }
        if let overlay = effects.overlay { self.overlay = overlay }
        for datagram in effects.datagrams { transmit(datagram, toServer: true, address: address) }
        if effects.finished { finished = true }
    }

    // MARK: Suspend, kill, resume

    /// The app goes to the background: the client freezes and its snapshot is kept
    /// (secret in `store`). Then the process goes away (its sockets with it).
    func suspend(store: MoshResumeStore) throws -> MoshResumeSnapshot {
        let suspended = try client.suspend(now: now, hostname: "fake", endpoint: MoshEndpoint(host: "192.0.2.1", port: 60001),
                                           serverPID: nil, takenAt: clock.date)
        try store.save(suspended.secret)
        finished = true
        addresses = []
        return suspended.snapshot
    }

    /// The process dies at this instant: nothing more is sent, its sockets are gone.
    func kill() {
        client.killForTesting()
        finished = true
        addresses = []
    }

    /// A new process continues the session from `snapshot` (secret from `store`), with a
    /// fresh app terminal of `cols` x `rows` and a new socket.
    func resume(_ snapshot: MoshResumeSnapshot, store: MoshResumeStore, cols: Int? = nil, rows: Int? = nil,
                contactTimeout: UInt64 = 15_000, keepTerminal: Bool = false) throws {
        let cols = cols ?? self.cols, rows = rows ?? self.rows
        let secret = try MoshClient.secret(for: snapshot, in: store)
        let clock = self.clock
        let display = client.predictionDisplay
        client = try MoshClient(resuming: secret, snapshot: snapshot, size: TerminalSize(cols: cols, rows: rows), now: now,
                                store: store, contactTimeout: contactTimeout, wallClock: { clock.date })
        client.predictionDisplay = display
        if keepTerminal {
            // The same process: the app keeps its terminal (and its scrollback).
            if app.cols != cols || app.rows != rows { app.resize(cols: cols, rows: rows) }
        } else {
            app = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: cols, rows: rows, scrollback: 100))
        }
        outputEvents = 0
        overlay = .empty
        finished = false
        failure = nil
        address = nextAddress
        nextAddress += 1
        addresses = [address]
        apply(client.start(now: now))
    }

    /// The current client is resumed (the server answered with a state it holds).
    var resumed: Bool { client.resume?.resumed ?? true }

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
    var serverScreen: String {
        let reference = server.referenceScreen(initialCols: cols, initialRows: rows)
        guard reference.cols == app.cols, reference.rows == app.rows else { return "size \(reference.cols)x\(reference.rows): " + Self.screenText(reference) }
        return Self.screenText(reference)
    }
    var appScreen: String { Self.screenText(app) }
    var mirrorScreen: String { Self.screenText(client.screens.display) }

    // MARK: Prediction invariants

    /// What is wrong with the overlay the app would draw right now, if anything:
    /// - it was computed for exactly the screen the app has (never a newer or older one);
    /// - it is what the engine computes for that screen now (nothing stale is held);
    /// - every key it draws is still unanswered: the server's echo ack has not reached it;
    /// - it only paints cells that differ from the screen, on the screen.
    func predictionViolations() -> [String] {
        guard !overlay.isEmpty, outputEvents >= overlay.afterOutput else { return [] }
        var out: [String] = []
        if overlay.afterOutput != outputEvents {
            out.append("t=\(now) overlay computed after output \(overlay.afterOutput) drawn over output \(outputEvents)")
        }
        let current = client.predictor.overlay(truth: client.screens.display, afterOutput: outputEvents)
        if current.cells != overlay.cells || current.cursor != overlay.cursor {
            out.append("t=\(now) overlay held is not the engine's for this screen: \(overlay) vs \(current)")
        }
        let echo = client.predictor.echoAck
        let frames = client.predictor.debugDisplayedFrames
        if frames.isEmpty { out.append("t=\(now) overlay shown with no drawable prediction") }
        for frame in frames where frame <= echo {
            out.append("t=\(now) prediction for user state \(frame) still drawn after echo ack \(echo)")
        }
        for cell in overlay.cells {
            guard cell.row >= 0, cell.row < app.rows, cell.col >= 0, cell.col < app.cols else {
                out.append("t=\(now) cell off screen: \(cell)")
                continue
            }
            let truth = Array(truthRow(cell.row))[cell.col]
            if String(truth) == cell.text { out.append("t=\(now) cell paints what is already there: \(cell)") }
        }
        if let c = overlay.cursor, c.row < 0 || c.row >= app.rows || c.col < 0 || c.col >= app.cols {
            out.append("t=\(now) cursor off screen: \(c)")
        }
        return out
    }

    /// With an oracle: what the drawn prediction shows must be exactly the server's screen
    /// after the keys it draws (on the rows of the predicted line, and the cursor).
    func oracleViolations() -> [String] {
        guard let oracle, !overlay.isEmpty, outputEvents >= overlay.afterOutput else { return [] }
        let drawable = client.predictor.debugDrawable
        let end = keysSent - client.predictor.debugState.typed + drawable.count
        guard let rows = drawable.rows, end >= 0, end < oracle.screens.count else {
            return ["t=\(now) overlay drawn but nothing drawable (end \(end), rows \(String(describing: drawable.rows)))"]
        }
        let expected = oracle.screens[end]
        var out: [String] = []
        for row in rows where row < app.rows && visibleRow(row) != expected.rows[row] {
            out.append("t=\(now) after \(end) keys row \(row) drawn \(visibleRow(row).debugDescription), will be \(expected.rows[row].debugDescription)")
        }
        let c = visibleCursor
        if c.x != expected.cursor.x || c.y != expected.cursor.y {
            out.append("t=\(now) after \(end) keys cursor drawn at \(c), will be at \(expected.cursor)")
        }
        if !out.isEmpty && ProcessInfo.processInfo.environment["CLACK_FUZZ_DUMP"] != nil {
            let previous: String = end > 0 ? oracle.screens[end - 1].rows.joined(separator: "\n") : ""
            var dump: String = "VIOLATION \(out)\nrecent: \(recentInput.joined(separator: " "))\n"
            dump += client.predictor.debugDump
            let display = client.screens.display
            dump += "wrapped rows (mirror): \((0..<display.rows).filter { display.getLine(row: $0)?.isWrapped == true })\n"
            dump += "truth:\n\(appScreen)\nexpected:\n\(expected.rows.joined(separator: "\n"))\nprevious expected:\n\(previous)"
            print(dump)
        }
        return out
    }

    /// The whole visible screen (truth with the overlay) is what the server will show once
    /// it has every key typed so far.
    var showsEverythingTyped: Bool {
        guard let oracle, let expected = oracle.screens.last else { return false }
        let c = visibleCursor
        return (0..<app.rows).allSatisfy { visibleRow($0) == expected.rows[$0] }
            && c.x == expected.cursor.x && c.y == expected.cursor.y
    }

    /// Records invariant violations after every step.
    func watchPredictions() -> ViolationLog {
        let log = ViolationLog()
        onStep = { h in log.items += h.predictionViolations() + h.oracleViolations() }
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

/// The server's screen as it will be after each number of keys: a second copy of the fake
/// shell, fed every key the moment it is typed (one engine key at a time), with its own
/// terminal. Valid while the shell's output depends only on the keys (no timed commands).
final class ScreenOracle {
    let shell: FakeShell
    let terminal: Terminal
    private(set) var screens: [(rows: [String], cursor: (x: Int, y: Int))] = []

    init(cols: Int, rows: Int) {
        shell = FakeShell(cols: cols, rows: rows)
        terminal = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: cols, rows: rows, scrollback: 0))
        terminal.feed(byteArray: Array("\u{1b}[?1h".utf8))
        terminal.feed(byteArray: [UInt8](shell.start()))
        record()
    }

    func type(_ bytes: Data) {
        for (_, range) in PredictionEngine.parseRanges(bytes) {
            terminal.feed(byteArray: [UInt8](shell.input(bytes.subdata(in: range), now: 0)))
            record()
        }
    }

    func resize(cols: Int, rows: Int) {
        terminal.resize(cols: cols, rows: rows)
        terminal.feed(byteArray: [UInt8](shell.resize(cols: cols, rows: rows)))
        record()
    }

    private func record() {
        let c = terminal.getCursorLocation()
        screens.append(((0..<terminal.rows).map { SimHarness.rowText(terminal, $0) }, (c.x, c.y)))
    }
}
