import Foundation
import ClackSSH
import ClackTransport
import SwiftTerm
import XCTest
@testable import ClackMosh

// MARK: - Environment

/// Integration target, from env vars only (never hardcode a host, user or key path here).
///   CLACK_TEST_HOST, CLACK_TEST_USER, CLACK_TEST_KEY (unencrypted test key),
///   CLACK_TEST_PORT (default 22). The host must run mosh-server and accept UDP to it.
struct MoshTestServer {
    let host: String
    let port: Int
    let user: String
    let keyText: String

    static func fromEnvironment() throws -> MoshTestServer {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["CLACK_TEST_HOST"], !host.isEmpty, let user = env["CLACK_TEST_USER"], !user.isEmpty,
              let keyPath = env["CLACK_TEST_KEY"], !keyPath.isEmpty
        else {
            throw XCTSkip("set CLACK_TEST_HOST, CLACK_TEST_USER and CLACK_TEST_KEY to run mosh integration tests")
        }
        let text = try String(contentsOfFile: (keyPath as NSString).expandingTildeInPath, encoding: .utf8)
        return MoshTestServer(host: host, port: env["CLACK_TEST_PORT"].flatMap(Int.init) ?? 22, user: user, keyText: text)
    }

    var credential: Credential { .privateKey(openSSH: keyText, passphrase: nil) }

    func profile(command: String? = nil) -> HostProfile {
        HostProfile(name: "test", hostname: host, port: port, username: user, auth: .password, startupCommand: command)
    }

    /// Server options for tests: strays die by themselves.
    static func options(networkTimeout: Int = 120, onBootstrap: (@Sendable (MoshConnectInfo) -> Void)? = nil) -> MoshTransport.ConnectOptions {
        var options = MoshTransport.ConnectOptions()
        options.server.networkTimeoutSeconds = networkTimeout
        options.onBootstrap = onBootstrap
        return options
    }

    func connectMosh(command: String? = nil, size: TerminalSize = TerminalSize(cols: 80, rows: 24),
                     options: MoshTransport.ConnectOptions = MoshTestServer.options()) async throws -> MoshTransport {
        let profile = profile(command: command)
        let credential = credential
        return try await withTimeout(45, "mosh connect") {
            try await MoshTransport.connect(host: profile, credential: credential, size: size, knownHostKey: nil,
                                            validateHostKey: { _, _ in true }, options: options)
        }
    }

    func connectSSH(command: String?, size: TerminalSize = TerminalSize(cols: 80, rows: 24)) async throws -> SSHTransport {
        let profile = profile(command: command)
        let credential = credential
        return try await withTimeout(30, "ssh connect") {
            try await SSHTransport.connect(host: profile, credential: credential, size: size, knownHostKey: nil,
                                           validateHostKey: { _, _ in true })
        }
    }

    /// Runs a harmless command over SSH and returns its (PTY-mangled) output.
    func run(_ command: String, timeout: Double = 30) async throws -> String {
        let ssh = try await connectSSH(command: command)
        let collected = OutputCollector()
        try await withTimeout(timeout, "remote command") {
            for await event in ssh.events {
                if case .output(let data) = event { collected.append(data) }
            }
        }
        return collected.text
    }

    /// Writes a file under /tmp on the server (base64 over the command line).
    func upload(_ contents: String, to path: String) async throws {
        precondition(path.hasPrefix("/tmp/"))
        let b64 = Data(contents.utf8).base64EncodedString()
        _ = try await run("printf %s \(b64) | base64 -d > \(path) && echo uploaded")
    }

    /// Fetches a file's raw bytes (base64 over the PTY, so no CR/LF translation hits them).
    func fetch(_ path: String) async throws -> Data {
        precondition(path.hasPrefix("/tmp/"))
        let text = try await run("base64 -w0 \(path); echo; echo END-OF-FETCH")
        guard let body = text.components(separatedBy: "\r\n").first, let data = Data(base64Encoded: body) else {
            throw NSError(domain: "fetch", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad fetch output: \(text.prefix(200))"])
        }
        return data
    }

    /// pids of this user's mosh-server processes.
    func moshServerPIDs() async throws -> Set<Int> {
        let text = try await run("pgrep -u \"$(id -un)\" mosh-server; echo END")
        return Set(text.split(whereSeparator: \.isNewline).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
    }
}

// MARK: - Headless screen fed by a transport

/// Consumes a transport's events into a headless SwiftTerm terminal and lets tests wait
/// for screen conditions.
actor HeadlessScreen {
    let terminal: Terminal
    private let delegate = NullTerminalDelegate()
    private(set) var bytes = Data()
    private(set) var closes: [Error?] = []
    private(set) var connectivity: [(at: Date, change: Connectivity)] = []
    private(set) var eventsAfterClose = 0
    private(set) var finished = false
    private(set) var lastEvent = Date()
    private var waiters: [UUID: (condition: @Sendable (HeadlessScreenState) -> Bool, what: String, continuation: CheckedContinuation<Void, Error>)] = [:]

    init(cols: Int, rows: Int) {
        terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: 500))
    }

    static func attach(_ events: AsyncStream<TransportEvent>, cols: Int = 80, rows: Int = 24) -> HeadlessScreen {
        let screen = HeadlessScreen(cols: cols, rows: rows)
        Task {
            for await event in events { await screen.append(event) }
            await screen.markFinished()
        }
        return screen
    }

    func feed(_ data: Data) {
        terminal.feed(byteArray: [UInt8](data))
    }

    private func append(_ event: TransportEvent) {
        lastEvent = Date()
        if !closes.isEmpty { eventsAfterClose += 1 }
        switch event {
        case .output(let data):
            bytes.append(data)
            terminal.feed(byteArray: [UInt8](data))
            outputCount += 1
        case .connectivity(let change):
            connectivity.append((Date(), change))
        case .closed(let error):
            closes.append(error)
        }
        check()
    }

    private func markFinished() {
        finished = true
        check()
    }

    func resize(cols: Int, rows: Int) { terminal.resize(cols: cols, rows: rows) }

    private(set) var outputCount = 0

    var state: HeadlessScreenState {
        HeadlessScreenState(text: screenText, finished: finished, connectivity: connectivity.map(\.change))
    }

    func waitForConnectivity(_ change: @escaping @Sendable (Connectivity) -> Bool, count: Int = 1, timeout: Double) async throws {
        try await wait(for: "connectivity event", timeout: timeout) { $0.connectivity.filter(change).count >= count }
    }

    var cursor: (x: Int, y: Int) { terminal.getCursorLocation() }

    var screenText: String {
        (0..<terminal.rows).map { row in rowText(row) }.joined(separator: "\n")
    }

    func rowText(_ row: Int) -> String {
        String((0..<terminal.cols).map { terminal.getCharacter(col: $0, row: row) ?? " " }.map { $0 == "\u{0}" ? " " : $0 })
    }

    func snapshot() -> ScreenSnapshot { ScreenSnapshot(terminal, title: delegate.title) }

    private func check() {
        let current = state
        for (id, waiter) in waiters where waiter.condition(current) {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    private func expire(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: TimedOut(what: waiter.what, screen: screenText))
    }

    func wait(for what: String, timeout: Double = 20, _ condition: @escaping @Sendable (HeadlessScreenState) -> Bool) async throws {
        if condition(state) { return }
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiters[id] = (condition, what, continuation)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.expire(id)
            }
        }
    }

    func waitForScreen(containing text: String, timeout: Double = 20) async throws {
        try await wait(for: "screen to contain \(text.debugDescription)", timeout: timeout) { $0.text.contains(text) }
    }

    func waitForFinish(timeout: Double = 20) async throws {
        try await wait(for: "the event stream to finish", timeout: timeout) { $0.finished }
    }

    /// Bounded wait until no events have arrived for `quiet` seconds.
    func settle(quiet: Double = 0.6, timeout: Double = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date().timeIntervalSince(lastEvent) < quiet {
            guard Date() < deadline else { throw TimedOut(what: "output to settle", screen: screenText) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

struct HeadlessScreenState: Sendable {
    let text: String
    let finished: Bool
    var connectivity: [Connectivity] = []
}

// MARK: - An impaired UDP path (real sockets, added delay / loss / reordering)

/// Wraps the real UDPLink: drops and delays datagrams in both directions on the
/// transport's own queue, so the session engine sees a slow, lossy, reordering link
/// to a real mosh-server.
final class ImpairedLink: DatagramLink {
    final class Dice: @unchecked Sendable {
        private let lock = NSLock()
        private var rng: SeededRandom
        init(seed: UInt64) { rng = SeededRandom(seed: seed) }
        func chance(_ p: Double) -> Bool { lock.withLock { rng.chance(p) } }
        func below(_ n: UInt64) -> UInt64 { lock.withLock { rng.below(n) } }
    }

    private let inner: DatagramLink
    private let queue: DispatchQueue
    private let profile: LinkProfile
    private let dice: Dice

    static func factory(_ profile: LinkProfile, seed: UInt64 = 1) -> LinkFactory {
        let dice = Dice(seed: seed)
        return { endpoint, queue, events in ImpairedLink(endpoint: endpoint, queue: queue, events: events, profile: profile, dice: dice) }
    }

    init(endpoint: MoshEndpoint, queue: DispatchQueue, events: LinkEvents, profile: LinkProfile, dice: Dice) {
        self.queue = queue
        self.profile = profile
        self.dice = dice
        var wrapped = events
        let deliver = events.datagram
        wrapped.datagram = { data in
            if dice.chance(profile.lossDown) { return }
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(ImpairedLink.delay(profile, dice)))) { deliver(data) }
        }
        inner = UDPLink(endpoint: endpoint, queue: queue, events: wrapped)
    }

    private static func delay(_ profile: LinkProfile, _ dice: Dice) -> UInt64 {
        var d = profile.oneWay
        if dice.chance(profile.reorder) { d += 1 + dice.below(max(profile.reorderExtra, 1)) }
        return d
    }

    func send(_ datagram: Data, completion: (() -> Void)?) {
        if dice.chance(profile.lossUp) { completion?(); return }
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(Self.delay(profile, dice)))) { [inner] in
            inner.send(datagram, completion: completion)
        }
    }

    func cancel() { inner.cancel() }
    var localPort: UInt16? { inner.localPort }
}

/// The latest prediction overlay from a transport.
actor OverlayWatcher {
    private(set) var latest = PredictionOverlay.empty
    private(set) var everShown = false
    private(set) var shownLog: [String] = []
    var recordShown = false

    static func attach(_ stream: AsyncStream<PredictionOverlay>) -> OverlayWatcher {
        let watcher = OverlayWatcher()
        Task { for await overlay in stream { await watcher.set(overlay) } }
        return watcher
    }

    private func set(_ overlay: PredictionOverlay) {
        latest = overlay
        if !overlay.cells.isEmpty {
            everShown = true
            if recordShown { shownLog.append(overlay.cells.map(\.text).joined()) }
        }
    }

    func startRecording() { recordShown = true; shownLog = [] }
}

final class NullTerminalDelegate: TerminalDelegate {
    private(set) var title: String?
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
    func setTerminalTitle(source: Terminal, title: String) { self.title = title }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    let screen: String
    var description: String { "timed out waiting for \(what); screen:\n\(screen)" }
}

func withTimeout<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimedOut(what: what, screen: "")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

// MARK: - Screen comparison

struct CellSnapshot: Equatable, CustomStringConvertible {
    var text: String
    var fg: Attribute.Color
    var bg: Attribute.Color
    var style: CharacterStyle
    var underline: UnderlineStyle
    var width: Int8

    var isBlank: Bool { text == " " }

    var description: String {
        "\(text.debugDescription) fg=\(fg) bg=\(bg) style=\(style.rawValue) ul=\(underline.rawValue) w=\(width)"
    }
}

struct ScreenSnapshot {
    let cols: Int
    let rows: Int
    let cells: [[CellSnapshot]]
    let cursor: (x: Int, y: Int)
    let title: String?

    init(_ terminal: Terminal, title: String? = nil) {
        self.title = title
        cols = terminal.cols
        rows = terminal.rows
        cells = (0..<terminal.rows).map { row in
            (0..<terminal.cols).map { col in
                let data = terminal.getCharData(col: col, row: row)
                var text = terminal.getText(col: col, row: row) ?? " "
                if text.isEmpty || text == "\u{0}" { text = " " }
                let attribute = data?.attribute ?? Attribute.empty
                return CellSnapshot(text: text, fg: attribute.fg, bg: attribute.bg, style: attribute.style,
                                    underline: attribute.underlineStyle, width: data?.width ?? 1)
            }
        }
        let location = terminal.getCursorLocation()
        cursor = (location.x, location.y)
    }

    func rowText(_ row: Int) -> String { cells[row].map(\.text).joined() }

    var text: String { (0..<rows).map(rowText).joined(separator: "\n") }

    /// Cell-by-cell differences. Blank cells compare by visible properties only
    /// (background, inverse, underline); a foreground colour on a blank cell is invisible.
    func differences(from truth: ScreenSnapshot, compareCursor: Bool = true) -> [Mismatch] {
        guard cols == truth.cols, rows == truth.rows else {
            return [Mismatch(kind: .size, description: "size differs: \(cols)x\(rows) vs truth \(truth.cols)x\(truth.rows)")]
        }
        var out: [Mismatch] = []
        for row in 0..<rows {
            for col in 0..<cols {
                let a = cells[row][col]
                let b = truth.cells[row][col]
                if a == b { continue }
                if a.isBlank && b.isBlank && a.bg == b.bg && a.style.contains(.inverse) == b.style.contains(.inverse)
                    && a.underline == b.underline && a.style.contains(.underline) == b.style.contains(.underline) {
                    continue
                }
                out.append(Mismatch(kind: .cell(row: row, col: col, mosh: a, truth: b),
                                    description: "row \(row) col \(col): mosh \(a) | truth \(b)"))
            }
        }
        // nil (never set) and "" (set to empty) look the same: mosh does not forward a
        // title "change" from empty to empty.
        if (title ?? "") != (truth.title ?? "") {
            out.append(Mismatch(kind: .size, description: "title: mosh \(String(describing: title)) | truth \(String(describing: truth.title))"))
        }
        if compareCursor && (cursor.x != truth.cursor.x || cursor.y != truth.cursor.y) {
            out.append(Mismatch(kind: .cursor(mosh: cursor, truth: truth.cursor, cols: cols),
                                description: "cursor: mosh (\(cursor.x),\(cursor.y)) | truth (\(truth.cursor.x),\(truth.cursor.y))"))
        }
        return out
    }
}

struct Mismatch: CustomStringConvertible {
    enum Kind {
        case size
        case cell(row: Int, col: Int, mosh: CellSnapshot, truth: CellSnapshot)
        case cursor(mosh: (x: Int, y: Int), truth: (x: Int, y: Int), cols: Int)
    }
    let kind: Kind
    let description: String
}
