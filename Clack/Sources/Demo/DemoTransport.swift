import Foundation
import ClackTransport
import SwiftTerm

/// A local, scripted `TerminalTransport`: no network. Prints an ANSI test screen
/// and runs a tiny line editor that echoes what is typed, so the terminal can be
/// exercised and screenshotted without a server.
///
/// Follows the protocol rules: output is yielded in order, the stream ends with
/// exactly one `.closed`, and `send`/`resize` after close throw `.closed`.
///
/// With an `EchoScript` it behaves like a slow link: typing echoes `delay` seconds
/// late, and meanwhile it predicts printable keys at the end of the line the way the
/// mosh engine does, so predicted echo can be seen and screenshotted with no server.
final class DemoTransport: PredictiveTransport, @unchecked Sendable {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    // Everything below is guarded by `lock`. Output is yielded while holding it,
    // so concurrent callers can't interleave or reorder their output.
    private let lock = NSLock()
    private var isClosed = false
    private var size: TerminalSize
    private var line: [UInt8] = []

    /// Makes the demo report a stalled link, then recover, like mosh on a dead network.
    struct StallScript: Sendable {
        /// Seconds after start to report `.stalled`.
        var stallAfter: Double
        /// How long before that report the last contact was (mosh notices a stall late).
        var silentFor: Double
        /// Seconds after start to report `.live` again.
        var liveAfter: Double

        /// Stalled from about 1 s in (reading "No contact for 10 s" by then), live at 25 s.
        static let screenshot = StallScript(stallAfter: 1, silentFor: 8, liveAfter: 25)
    }

    /// Echo late and predict meanwhile.
    struct EchoScript: Sendable {
        var delay: Double
        /// Underline predictions (as on a very slow link).
        var flagged = false
    }

    private let echo: EchoScript?
    private let predictions: AsyncStream<EchoPrediction>
    private let predictionContinuation: AsyncStream<EchoPrediction>.Continuation
    private let echoQueue = DispatchQueue(label: "clack.demo.echo")
    /// What the app's terminal shows, to know where predictions go (echo mode only).
    private var mirror: Terminal?
    private let mirrorDelegate = MirrorDelegate()
    private var outputCount = 0
    private var resizeCount = 0
    private var predicted: [EchoPrediction.Cell] = []
    /// Chunks with unpredictable keys (return, control keys) still on their way:
    /// nothing is predicted until they have been echoed.
    private var barriers = 0
    /// How many cells each chunk still on its way predicted, oldest first.
    private var chunkPredictions: [Int] = []
    private var predictionMode = PredictionMode.adaptive

    /// The line the echo demo starts with, then types again for the screenshots.
    static let echoDemoLine = "echo predicted text"

    init(size: TerminalSize, stall: StallScript? = nil, echo: EchoScript? = nil) {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        (predictions, predictionContinuation) = AsyncStream.makeStream(of: EchoPrediction.self,
                                                                       bufferingPolicy: .bufferingNewest(1))
        self.size = size
        self.echo = echo
        if echo != nil {
            var options = TerminalOptions.default
            options.cols = max(size.cols, 1)
            options.rows = max(size.rows, 1)
            options.scrollback = 10_000
            mirror = Terminal(delegate: mirrorDelegate, options: options)
        }
        lock.withLock {
            if echo != nil {
                // A steady block caret, so a screenshot shows it unless it is hidden.
                emit("\u{1b}[2 q" + Self.testScreen(size: size) + Self.prompt + Self.echoDemoLine + "\r\n"
                     + "predicted text\r\n" + Self.prompt)
            } else {
                emit(Self.testScreen(size: size) + Self.prompt)
            }
        }
        if let stall {
            DispatchQueue.global().asyncAfter(deadline: .now() + stall.stallAfter) { [weak self] in
                self?.report(.stalled(since: Date().addingTimeInterval(-stall.silentFor)))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + stall.liveAfter) { [weak self] in
                self?.report(.live)
            }
        }
    }

    private func report(_ connectivity: Connectivity) {
        lock.withLock {
            // Never after `.closed`.
            guard !isClosed else { return }
            continuation.yield(.connectivity(connectivity))
        }
    }

    func send(_ bytes: Data) async throws {
        if let echo {
            try lock.withLock {
                guard !isClosed else { throw TransportError.closed }
                predict(bytes)
            }
            echoQueue.asyncAfter(deadline: .now() + echo.delay) { [weak self] in self?.echoLate(bytes) }
            return
        }
        try lock.withLock {
            guard !isClosed else { throw TransportError.closed }
            echoLocked(bytes)
        }
    }

    private func echoLate(_ bytes: Data) {
        lock.withLock {
            guard !isClosed else { return }
            echoLocked(bytes)
            // The echo is on screen now: those predictions are done.
            if Self.printablePrefix(bytes) < bytes.count { barriers = max(0, barriers - 1) }
            let done = chunkPredictions.isEmpty ? 0 : chunkPredictions.removeFirst()
            predicted.removeFirst(min(done, predicted.count))
            publishPrediction()
        }
    }

    private func echoLocked(_ bytes: Data) {
        var out: [UInt8] = []
        var shouldClose = false
        if bytes.first == 0x1b {
            // One key press of the escape kind (esc, arrows, function keys) per send.
            out += Self.dim("<\(Self.describeEscape(Array(bytes)))>").utf8
        } else {
            for byte in bytes {
                if handle(byte, into: &out) { shouldClose = true; break }
            }
        }
        emit(bytes: out)
        if shouldClose { finishLocked(error: nil) }
    }

    func resize(_ newSize: TerminalSize) async throws {
        try lock.withLock {
            guard !isClosed else { throw TransportError.closed }
            size = newSize
            resizeCount += 1
            mirror?.resize(cols: max(newSize.cols, 1), rows: max(newSize.rows, 1))
            predicted = []
            chunkPredictions = chunkPredictions.map { _ in 0 }
            publishPrediction()
        }
    }

    // MARK: - Predictions (echo mode)

    func predictionUpdates() -> AsyncStream<EchoPrediction> { predictions }

    func setPredictionMode(_ mode: PredictionMode) async {
        lock.withLock {
            predictionMode = mode
            if mode == .never {
                predicted = []
                chunkPredictions = chunkPredictions.map { _ in 0 }
            }
            publishPrediction()
        }
    }

    /// Printable ASCII at the end of the line, never into the last column; anything
    /// else stops predicting until it has been echoed.
    private func predict(_ bytes: Data) {
        guard let mirror else { return }
        let printable = Self.printablePrefix(bytes)
        var made = 0
        defer {
            if printable < bytes.count { barriers += 1 }
            chunkPredictions.append(made)
            publishPrediction()
        }
        guard predictionMode != .never, barriers == 0 else { return }
        let cursor = mirror.getCursorLocation()
        for byte in bytes.prefix(printable) {
            let col = (predicted.last?.col ?? cursor.x - 1) + 1
            guard col < mirror.cols - 1 else { return }
            predicted.append(EchoPrediction.Cell(row: cursor.y, col: col, text: String(UnicodeScalar(byte)),
                                                 flagged: echo?.flagged ?? false))
            made += 1
        }
    }

    private func publishPrediction() {
        let cursor = predicted.last.map { EchoPrediction.Position(row: $0.row, col: $0.col + 1) }
        predictionContinuation.yield(EchoPrediction(cells: predicted, cursor: cursor, afterOutput: outputCount,
                                                    afterResizes: resizeCount))
    }

    private static func printablePrefix(_ bytes: Data) -> Int {
        if bytes.first == 0x1b { return 0 }
        return bytes.prefix { (0x20...0x7e).contains($0) }.count
    }

    private final class MirrorDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    func close() async {
        lock.withLock { finishLocked(error: nil) }
    }

    // MARK: - Line editor

    /// Returns true when the session should end.
    private func handle(_ byte: UInt8, into out: inout [UInt8]) -> Bool {
        func put(_ text: String) { out += text.utf8 }
        switch byte {
        case 0x0d, 0x0a:
            let command = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            line = []
            put("\r\n")
            if command == "exit" || command == "logout" {
                put("logout\r\n")
                return true
            }
            put(run(command) + Self.prompt)
        case 0x7f, 0x08:
            guard !line.isEmpty else { break }
            // Drop one UTF-8 scalar: continuation bytes, then the lead byte.
            while let last = line.last, last & 0xC0 == 0x80 { line.removeLast() }
            if !line.isEmpty { line.removeLast() }
            put("\u{8} \u{8}")
        case 0x03:
            line = []
            put(Self.color("^C", 33) + "\r\n" + Self.prompt)
        case 0x04:
            if line.isEmpty {
                put("\r\nlogout\r\n")
                return true
            }
        case 0x0c:
            put("\u{1b}[H\u{1b}[2J" + Self.prompt + String(decoding: line, as: UTF8.self))
        case 0x09:
            put(Self.dim("<tab>"))
        case 0x00..<0x20:
            // Other control keys: show them in caret notation so ctrl+key is visible.
            put(Self.color("^" + String(UnicodeScalar(byte + 0x40)), 33))
        default:
            // Printable ASCII or a UTF-8 byte: echo it raw, the terminal decodes.
            line.append(byte)
            out.append(byte)
        }
        return false
    }

    private func run(_ command: String) -> String {
        switch command {
        case "":
            return ""
        case "help":
            return ([
                "demo session commands:",
                "  ls      the demo home folder (ls -a, ls -l, ls -la)",
                "  colors  the test screen again",
                "  size    terminal size in cells",
                "  bell    ring the terminal bell (bell 5: in 5 seconds)",
                "  title   set the window title (title build done)",
                "  clear   clear the screen",
            ] + DemoFindCommands.help + [
                "  exit    end the session",
                "Typed keys echo; control keys show as ^X.",
            ]).joined(separator: "\r\n") + "\r\n"
        case "ls", "ls -a", "ls -l", "ls -la", "ls -al", "ll":
            // "ls -la" -> "la"; ll is ls -la.
            let flags = command == "ll" ? "la" : String(command.dropFirst(2)).replacingOccurrences(of: " -", with: "")
            return DemoListing.home(long: flags.contains("l"), all: flags.contains("a"), cols: size.cols)
        case "colors":
            return Self.testScreen(size: size)
        case "size":
            return "\(size.cols) cols x \(size.rows) rows\r\n"
        case "clear":
            return "\u{1b}[H\u{1b}[2J"
        case "bell":
            return "\u{07}"
        case _ where command.hasPrefix("bell "):
            // Later, so there's time to leave the app (bell notifications).
            guard let seconds = Double(command.dropFirst(5).trimmingCharacters(in: .whitespaces)),
                  seconds >= 0, seconds <= 600 else { return "usage: bell [seconds]\r\n" }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self else { return }
                self.lock.withLock { if !self.isClosed { self.emit("\u{07}") } }
            }
            return Self.dim("bell in \(command.dropFirst(5).trimmingCharacters(in: .whitespaces)) s") + "\r\n"
        case _ where command.hasPrefix("title "):
            return "\u{1b}]2;" + String(command.dropFirst(6).filter { (0x20..<0x7f).contains($0.asciiValue ?? 0) }) + "\u{1b}\\"
        default:
            return DemoFindCommands.run(command, cols: size.cols) ?? "demo: \(command): not a real shell (try help)\r\n"
        }
    }

    // MARK: - Output

    private func emit(_ text: String) {
        emit(bytes: Array(text.utf8))
    }

    private func emit(bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        mirror?.feed(byteArray: bytes)
        outputCount += 1
        continuation.yield(.output(Data(bytes)))
    }

    private func finishLocked(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        continuation.yield(.closed(error))
        continuation.finish()
        predictionContinuation.finish()
    }

    // MARK: - ANSI test screen

    static let prompt = "\u{1b}[1;32mdemo\u{1b}[0m:\u{1b}[1;34m~\u{1b}[0m$ "

    static func color(_ s: String, _ sgr: Int) -> String { "\u{1b}[\(sgr)m\(s)\u{1b}[0m" }
    static func dim(_ s: String) -> String { "\u{1b}[2;36m\(s)\u{1b}[0m" }

    static func describeEscape(_ bytes: [UInt8]) -> String {
        switch bytes {
        case [0x1b]: return "esc"
        case [0x1b, 0x5b, 0x41], [0x1b, 0x4f, 0x41]: return "up"
        case [0x1b, 0x5b, 0x42], [0x1b, 0x4f, 0x42]: return "down"
        case [0x1b, 0x5b, 0x43], [0x1b, 0x4f, 0x43]: return "right"
        case [0x1b, 0x5b, 0x44], [0x1b, 0x4f, 0x44]: return "left"
        default:
            let tail = bytes.dropFirst().map { $0 >= 0x20 && $0 < 0x7f ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }
            return "esc " + tail.joined()
        }
    }

    static func testScreen(size: TerminalSize) -> String {
        let width = max(20, min(size.cols, 80))
        var s = "\u{1b}[0m"
        func line(_ text: String = "") { s += text + "\u{1b}[0m\r\n" }

        let title = " Clack demo session "
        let pad = max(0, width - title.count)
        line("\u{1b}[1;7m" + title + String(repeating: " ", count: pad))
        line("No network. Type to echo; \u{1b}[1mhelp\u{1b}[0m for commands.")
        line()

        // 16 ANSI colours: normal row and bright row.
        var normal = "", bright = ""
        for i in 0..<8 {
            normal += "\u{1b}[\(40 + i)m  "
            bright += "\u{1b}[\(100 + i)m  "
        }
        line(normal + "\u{1b}[0m " + color("ansi", 2))
        line(bright + "\u{1b}[0m " + color("bright", 2))

        // 256-colour cube, one row per red level, as many cells as fit.
        let cubeCells = min(36, width)
        for red in 0..<6 {
            var row = ""
            for i in 0..<cubeCells {
                let green = i / 6, blue = i % 6
                row += "\u{1b}[48;5;\(16 + red * 36 + green * 6 + blue)m "
            }
            line(row)
        }
        // Grey ramp.
        var grey = ""
        for i in 0..<min(24, width) { grey += "\u{1b}[48;5;\(232 + i)m " }
        line(grey)

        // Truecolour hue sweep.
        var sweep = ""
        let cells = width
        for i in 0..<cells {
            let (r, g, b) = hue(Double(i) / Double(cells))
            sweep += "\u{1b}[48;2;\(r);\(g);\(b)m "
        }
        line(sweep)
        line()

        line("\u{1b}[1mbold\u{1b}[0m \u{1b}[2mdim\u{1b}[0m \u{1b}[3mitalic\u{1b}[0m \u{1b}[4munderline\u{1b}[0m \u{1b}[9mstrike\u{1b}[0m \u{1b}[7minverse\u{1b}[0m")
        line(color("red", 31) + " " + color("green", 32) + " " + color("yellow", 33) + " "
             + color("blue", 34) + " " + color("magenta", 35) + " " + color("cyan", 36) + " " + color("white", 37))
        line(color("red", 91) + " " + color("green", 92) + " " + color("yellow", 93) + " "
             + color("blue", 94) + " " + color("magenta", 95) + " " + color("cyan", 96) + " " + color("grey", 90))
        line("┌─────┬─────┐  ░▒▓█  λ → ✓")
        line("│ box │ ok  │  日本語  café")
        line("└─────┴─────┘  ⠿ ⣿  ❯ ➜")
        line(dim("\(size.cols)x\(size.rows) cells"))
        line()
        return s
    }

    private static func hue(_ h: Double) -> (Int, Int, Int) {
        let x = h * 6
        let f = x - floor(x)
        let q = Int((1 - f) * 255), t = Int(f * 255)
        switch Int(x) % 6 {
        case 0: return (255, t, 0)
        case 1: return (q, 255, 0)
        case 2: return (0, 255, t)
        case 3: return (0, q, 255)
        case 4: return (t, 0, 255)
        default: return (255, 0, q)
        }
    }
}
