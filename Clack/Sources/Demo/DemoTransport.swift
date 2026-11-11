import Foundation
import ClackTransport

/// A local, scripted `TerminalTransport`: no network. Prints an ANSI test screen
/// and runs a tiny line editor that echoes what is typed, so the terminal can be
/// exercised and screenshotted without a server.
///
/// Follows the protocol rules: output is yielded in order, the stream ends with
/// exactly one `.closed`, and `send`/`resize` after close throw `.closed`.
final class DemoTransport: TerminalTransport, @unchecked Sendable {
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

    init(size: TerminalSize, stall: StallScript? = nil) {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        self.size = size
        lock.withLock {
            emit(Self.testScreen(size: size) + Self.prompt)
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
        try lock.withLock {
            guard !isClosed else { throw TransportError.closed }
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
    }

    func resize(_ newSize: TerminalSize) async throws {
        try lock.withLock {
            guard !isClosed else { throw TransportError.closed }
            size = newSize
        }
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
            return [
                "demo session commands:",
                "  colors  the test screen again",
                "  size    terminal size in cells",
                "  clear   clear the screen",
                "  exit    end the session",
                "Typed keys echo; control keys show as ^X.",
            ].joined(separator: "\r\n") + "\r\n"
        case "colors":
            return Self.testScreen(size: size)
        case "size":
            return "\(size.cols) cols x \(size.rows) rows\r\n"
        case "clear":
            return "\u{1b}[H\u{1b}[2J"
        default:
            return "demo: \(command): not a real shell (try help)\r\n"
        }
    }

    // MARK: - Output

    private func emit(_ text: String) {
        emit(bytes: Array(text.utf8))
    }

    private func emit(bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        continuation.yield(.output(Data(bytes)))
    }

    private func finishLocked(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        continuation.yield(.closed(error))
        continuation.finish()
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
             + color("blue", 34) + " " + color("magenta", 35) + " " + color("cyan", 36))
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
