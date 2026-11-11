import Foundation

/// A scripted program behind the fake server's pty. In shell mode it is a line editor that
/// leaves the screen exactly as bash's readline does (the facts are in Prediction.swift's
/// header): text flows across rows, a line that reaches the end of a row takes the next
/// one at once (" \r"), insertions and deletions rewrite the rest of the line, Left at the
/// start and Right at the end ring the bell. It has history (Up/Down), Home/End (also ^A
/// ^E), word moves (ESC b/f, ctrl-arrows), Delete, ^U ^K ^W ^C ^L, Tab completion of
/// command names, and bracketed paste (enabled at every prompt, like bash 5.2).
///
/// Commands:
///   pw         password prompt (no echo) until Enter
///   vi         full-screen editor: i = insert (mid-line insertion shifts the line; backspace
///              stops at where the insert began, as in vi), ESC = leave insert, :q Enter = quit
///   jumpy      echoes each character on row 7, then parks the cursor at row 12, col 30;
///              Enter leaves
///   slow       echo of the next line's characters arrives 400 ms late
///   bg [N]     N ms (150) later prints a job notice and redraws the line (like bash)
///   jump N     N ms later moves the cursor elsewhere (row 12, col 30)
///   rewrite N  N ms later redraws the line with "!!" after it (over cells we predict)
///   seq N      prints N numbered lines
///   echo ...   prints its arguments
///   clear      clears the screen
final class FakeShell {
    private(set) var cols: Int
    private(set) var rows: Int
    let prompt = "$ "
    static let commands = ["clear", "echo", "jumpy", "pw", "rewrite", "seq", "slow", "vi"]

    // The line editor.
    private(set) var line: [Character] = []
    private(set) var pos = 0
    private(set) var history: [String] = []
    private var historyIndex: Int?
    /// Where the terminal cursor is and how far the drawn line reaches, as indexes into
    /// prompt + line (the prompt starts at 0, at column 0 of some row).
    private var shown = 0
    private var drawnLength = 0
    private var paste: [UInt8]?

    private enum Mode { case shell, password, vi, viInsert, jumpy }
    private var mode: Mode = .shell
    private var viLine: [Character] = []
    private var viCol = 0
    private var viInsertStart = 0
    private var viColon = false
    private var jumpyCount = 0
    private var slowEcho = false
    private var timed: [(at: UInt64, bytes: () -> Data)] = []
    private var pendingEscape: [UInt8] = []
    private var pendingUTF8: [UInt8] = []

    init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }

    private var promptOut: String { "\u{1b}[?2004h" + prompt }

    func start() -> Data {
        shown = prompt.count
        drawnLength = prompt.count
        return Data(promptOut.utf8)
    }

    func resize(cols: Int, rows: Int) -> Data {
        self.cols = cols
        self.rows = rows
        // Redraw everything, like a shell or editor on SIGWINCH.
        switch mode {
        case .shell, .password:
            shown = 0
            drawnLength = 0
            if mode == .password { return Data(("\u{1b}[H\u{1b}[2J" + prompt).utf8) }
            return Data(("\u{1b}[H\u{1b}[2J" + redraw(from: 0)).utf8)
        case .jumpy:
            return Data(("\u{1b}[H\u{1b}[2J\u{1b}[12;30H").utf8)
        case .vi, .viInsert:
            return Data(viScreen().utf8)
        }
    }

    func tick(now: UInt64) -> Data {
        var out = Data()
        timed.sort { $0.at < $1.at }
        while let first = timed.first, first.at <= now {
            timed.removeFirst()
            out.append(first.bytes())
        }
        return out
    }

    func nextWake(now: UInt64) -> UInt64? { timed.map(\.at).min() }

    // MARK: Input

    private enum Key: Equatable {
        case char(Character), backspace, delete, left, right, home, end, up, down, wordLeft, wordRight
        case enter, tab, killLine, killToEnd, wordRubout, interrupt, clearScreen, escape, other
    }

    func input(_ bytes: Data, now: UInt64) -> Data {
        var out = ""
        for byte in [UInt8](bytes) {
            if paste != nil {
                paste!.append(byte)
                let end = Array("\u{1b}[201~".utf8)
                if paste!.count >= end.count, Array(paste!.suffix(end.count)) == end {
                    let text = String(decoding: paste!.dropLast(end.count), as: UTF8.self)
                    paste = nil
                    out += pasted(text.filter { $0.isLetter || $0.isNumber || $0.isPunctuation || $0.isSymbol || $0 == " " })
                }
                continue
            }
            if !pendingEscape.isEmpty || byte == 0x1b {
                pendingEscape.append(byte)
                if let key = escapeKey() { out += handle(key, now: now) }
                continue
            }
            if !pendingUTF8.isEmpty || byte >= 0x80 {
                pendingUTF8.append(byte)
                if let s = String(bytes: pendingUTF8, encoding: .utf8), let ch = s.first {
                    pendingUTF8.removeAll()
                    out += handle(.char(ch), now: now)
                } else if pendingUTF8.count >= 4 {
                    pendingUTF8.removeAll()
                }
                continue
            }
            out += handle(Self.key(byte), now: now)
        }
        // A lone ESC (vi) is complete at the end of a chunk.
        if pendingEscape == [0x1b] {
            pendingEscape.removeAll()
            out += handle(.escape, now: now)
        }
        if slowEcho && mode == .shell && !out.isEmpty && !out.contains("\r\n") {
            let delayed = Data(out.utf8)
            timed.append((now + 400, { delayed }))
            return Data()
        }
        return Data(out.utf8)
    }

    private static func key(_ byte: UInt8) -> Key {
        switch byte {
        case 0x0d: return .enter
        case 0x09: return .tab
        case 0x7f: return .backspace
        case 0x01: return .home
        case 0x05: return .end
        case 0x15: return .killLine
        case 0x0b: return .killToEnd
        case 0x17: return .wordRubout
        case 0x03: return .interrupt
        case 0x0c: return .clearScreen
        case 0x20...0x7e: return .char(Character(UnicodeScalar(byte)))
        default: return .other
        }
    }

    private func escapeKey() -> Key? {
        let seq = pendingEscape
        guard seq.count >= 2 else { return nil }
        let text = String(decoding: seq, as: UTF8.self)
        if seq[1] == UInt8(ascii: "[") {
            guard seq.count >= 3, (0x40...0x7e).contains(seq[seq.count - 1]) else { return nil }
        } else if seq[1] == UInt8(ascii: "O") {
            guard seq.count >= 3 else { return nil }
        }
        pendingEscape.removeAll()
        switch text {
        case "\u{1b}[C", "\u{1b}OC": return .right
        case "\u{1b}[D", "\u{1b}OD": return .left
        case "\u{1b}[A", "\u{1b}OA": return .up
        case "\u{1b}[B", "\u{1b}OB": return .down
        case "\u{1b}[H", "\u{1b}OH", "\u{1b}[1~": return .home
        case "\u{1b}[F", "\u{1b}OF", "\u{1b}[4~": return .end
        case "\u{1b}[3~": return .delete
        case "\u{1b}[1;5D", "\u{1b}b": return .wordLeft
        case "\u{1b}[1;5C", "\u{1b}f": return .wordRight
        case "\u{1b}[200~":
            paste = []
            return .other
        default: return .other
        }
    }

    private func handle(_ key: Key, now: UInt64) -> String {
        switch mode {
        case .password:
            if key == .enter { mode = .shell; return "\r\nok\r\n" + newPrompt() }
            return ""
        case .vi:
            return viNormal(key)
        case .viInsert:
            return viInsert(key)
        case .jumpy:
            if key == .enter { mode = .shell; return "\u{1b}[H\u{1b}[2J" + newPrompt() }
            if case .char(let ch) = key {
                jumpyCount += 1
                return "\u{1b}[7;\(jumpyCount)H\(ch)\u{1b}[12;30H"
            }
            return ""
        case .shell:
            return shell(key, now: now)
        }
    }

    // MARK: The line editor

    private var display: [Character] { Array(prompt) + line }

    /// Moves the terminal cursor to display index `target`, as readline would.
    private func cursorTo(_ target: Int) -> String {
        let r1 = shown / cols, c1 = shown % cols, r2 = target / cols, c2 = target % cols
        shown = target
        if r1 == r2 && c1 == c2 { return "" }
        if r1 == r2 && c2 == c1 - 1 { return "\u{8}" }
        var s = ""
        if r2 < r1 { s += "\u{1b}[\(r1 - r2)A" } else if r2 > r1 { s += "\u{1b}[\(r2 - r1)B" }
        if c2 != c1 { s += c2 == 0 ? "\r" : "\r\u{1b}[\(c2)C" }
        return s
    }

    /// Rewrites the line from display index `start` on, erases what is left of a longer
    /// line drawn before, and puts the cursor at the editing position.
    private func redraw(from start: Int) -> String {
        var s = cursorTo(start)
        let text = display
        let length = text.count
        if start < length {
            s += String(text[start...])
            shown = length
            // At the end of a row: take the next row now (readline's " \r").
            if length % cols == 0 { s += " \r" }
        }
        if drawnLength > length {
            s += cursorTo(length) + "\u{1b}[K"
            let lastRow = (drawnLength - 1) / cols
            var row = length / cols
            while row < lastRow {
                s += "\u{1b}[B\r\u{1b}[K"
                row += 1
                shown = row * cols
            }
        }
        drawnLength = length
        return s + cursorTo(prompt.count + pos)
    }

    private func newPrompt() -> String {
        line = []
        pos = 0
        historyIndex = nil
        shown = prompt.count
        drawnLength = prompt.count
        return promptOut
    }

    private func insert(_ text: [Character]) -> String {
        guard !text.isEmpty else { return "" }
        let start = prompt.count + pos
        line.insert(contentsOf: text, at: pos)
        pos += text.count
        return redraw(from: start)
    }

    private func pasted(_ text: String) -> String {
        guard mode == .shell else { return "" }
        return insert(Array(text))
    }

    private func isWordChar(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber }

    private func shell(_ key: Key, now: UInt64) -> String {
        switch key {
        case .char(let ch):
            return insert([ch])
        case .backspace:
            guard pos > 0 else { return "\u{07}" }
            line.remove(at: pos - 1)
            pos -= 1
            return redraw(from: prompt.count + pos)
        case .delete:
            guard pos < line.count else { return "\u{07}" }
            line.remove(at: pos)
            return redraw(from: prompt.count + pos)
        case .left:
            guard pos > 0 else { return "\u{07}" }
            pos -= 1
            return cursorTo(prompt.count + pos)
        case .right:
            guard pos < line.count else { return "\u{07}" }
            pos += 1
            return cursorTo(prompt.count + pos)
        case .home:
            pos = 0
            return cursorTo(prompt.count)
        case .end:
            pos = line.count
            return cursorTo(prompt.count + pos)
        case .wordLeft:
            while pos > 0 && !isWordChar(line[pos - 1]) { pos -= 1 }
            while pos > 0 && isWordChar(line[pos - 1]) { pos -= 1 }
            return cursorTo(prompt.count + pos)
        case .wordRight:
            while pos < line.count && !isWordChar(line[pos]) { pos += 1 }
            while pos < line.count && isWordChar(line[pos]) { pos += 1 }
            return cursorTo(prompt.count + pos)
        case .up, .down:
            guard !history.isEmpty else { return "\u{07}" }
            var index = historyIndex ?? history.count
            index += key == .up ? -1 : 1
            guard index >= 0, index <= history.count else { return "\u{07}" }
            historyIndex = index
            line = index == history.count ? [] : Array(history[index])
            pos = line.count
            return redraw(from: prompt.count)
        case .tab:
            var start = pos
            while start > 0 && line[start - 1] != " " { start -= 1 }
            let word = String(line[start..<pos])
            let matches = Self.commands.filter { $0.hasPrefix(word) }
            guard start == 0, !word.isEmpty, matches.count == 1 else { return "\u{07}" }
            return insert(Array(matches[0].dropFirst(word.count)) + [" "])
        case .killLine:
            line.removeFirst(pos)
            pos = 0
            return redraw(from: prompt.count)
        case .killToEnd:
            line.removeLast(line.count - pos)
            return redraw(from: prompt.count + pos)
        case .wordRubout:
            var start = pos
            while start > 0 && line[start - 1] == " " { start -= 1 }
            while start > 0 && line[start - 1] != " " { start -= 1 }
            line.removeSubrange(start..<pos)
            pos = start
            return redraw(from: prompt.count + pos)
        case .interrupt:
            let s = cursorTo(display.count) + "^C\u{1b}[?2004l\r\n"
            return s + newPrompt()
        case .clearScreen:
            shown = 0
            drawnLength = 0
            return "\u{1b}[H\u{1b}[2J" + redraw(from: 0)
        case .enter:
            let command = String(line)
            let s = cursorTo(display.count) + "\u{1b}[?2004l\r\n"
            if !command.trimmingCharacters(in: .whitespaces).isEmpty { history.append(command) }
            line = []
            pos = 0
            return s + run(command, now: now)
        case .escape, .other:
            return ""
        }
    }

    // MARK: Commands

    private func run(_ command: String, now: UInt64) -> String {
        let words = command.split(separator: " ")
        slowEcho = false
        switch words.first {
        case "pw"?:
            mode = .password
            return "Password: "
        case "vi"?:
            // Like mosh-server: the client never sees the alternate screen, only redraws.
            mode = .vi
            viLine = []
            viCol = 0
            return viScreen()
        case "jumpy"?:
            mode = .jumpy
            jumpyCount = 0
            return "\u{1b}[H\u{1b}[2J\u{1b}[12;30H"
        case "slow"?:
            slowEcho = true
            return newPrompt()
        case "bg"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { [unowned self] in
                var s = self.cursorTo(self.display.count) + "\r\n[1]+  Done\r\n"
                self.shown = 0
                self.drawnLength = 0
                s += self.redraw(from: 0)
                return Data(s.utf8)
            }))
            return newPrompt()
        case "jump"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { Data("\u{1b}[12;30H".utf8) }))
            return newPrompt()
        case "rewrite"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { [unowned self] in
                var s = self.cursorTo(0) + "\u{1b}[J" + self.prompt + String(self.line) + "!!"
                self.shown = self.display.count + 2
                self.drawnLength = self.shown
                s += self.cursorTo(self.prompt.count + self.pos)
                return Data(s.utf8)
            }))
            return newPrompt()
        case "seq"?:
            let n = words.count > 1 ? Int(words[1]) ?? 1 : 1
            return (1...max(n, 1)).map { "line \($0)\r\n" }.joined() + newPrompt()
        case "echo"?:
            return words.dropFirst().joined(separator: " ") + "\r\n" + newPrompt()
        case "colors"?:
            // N rows of words in every kind of colour and style, filling the width.
            let n = words.count > 1 ? Int(words[1]) ?? 1 : 1
            var s = ""
            for row in 0..<max(n, 1) {
                var col = 0, i = row
                while col + 7 < cols {
                    let sgr = ["1;3\(i % 8)", "38;5;\(i % 256);48;5;\((i * 7) % 256)", "4;38;2;\(i % 256);\((i * 3) % 256);90",
                               "7", "3;9;35", "0"][i % 6]
                    s += "\u{1b}[\(sgr)mw\(String(format: "%05d", i))\u{1b}[0m "
                    col += 7
                    i += 1
                }
                s += "\r\n"
            }
            return s + newPrompt()
        case "clear"?:
            return "\u{1b}[H\u{1b}[2J" + newPrompt()
        case nil:
            return newPrompt()
        default:
            return "\(words[0]): command not found\r\n" + newPrompt()
        }
    }

    // MARK: vi

    private func viScreen() -> String {
        var s = "\u{1b}[H\u{1b}[2J" + String(viLine)
        for row in 1..<rows { s += "\u{1b}[\(row + 1);1H~" }
        return s + "\u{1b}[1;\(viCol + 1)H"
    }

    private func viRedraw(from col: Int) -> String {
        "\u{1b}[1;\(col + 1)H" + String(viLine[col...]) + "\u{1b}[K\u{1b}[1;\(viCol + 1)H"
    }

    private func viInsert(_ key: Key) -> String {
        switch key {
        case .escape:
            mode = .vi
            viCol = max(viCol - 1, 0)
            return "\u{1b}[\(rows);1H\u{1b}[K\u{1b}[1;\(viCol + 1)H"
        case .char(let ch):
            viLine.insert(ch, at: viCol)
            viCol += 1
            return viRedraw(from: viCol - 1)
        case .backspace:
            // vi's default: no backspacing over text that was there before this insert.
            guard viCol > viInsertStart else { return "" }
            viLine.remove(at: viCol - 1)
            viCol -= 1
            return viRedraw(from: viCol)
        case .left:
            guard viCol > 0 else { return "" }
            viCol -= 1
            viInsertStart = viCol
            return "\u{1b}[1;\(viCol + 1)H"
        case .right:
            guard viCol < viLine.count else { return "" }
            viCol += 1
            viInsertStart = viCol
            return "\u{1b}[1;\(viCol + 1)H"
        default:
            return ""
        }
    }

    private func viNormal(_ key: Key) -> String {
        if viColon {
            if key == .char("q") { return "q" }
            if key == .enter {
                viColon = false
                mode = .shell
                return "\u{1b}[H\u{1b}[2J" + newPrompt()
            }
            return ""
        }
        switch key {
        case .char("i"):
            mode = .viInsert
            viInsertStart = viCol
            return "\u{1b}[\(rows);1H-- INSERT --\u{1b}[1;\(viCol + 1)H"
        case .char("a"):
            mode = .viInsert
            viCol = min(viCol + 1, viLine.count)
            viInsertStart = viCol
            return "\u{1b}[\(rows);1H-- INSERT --\u{1b}[1;\(viCol + 1)H"
        case .char(":"):
            viColon = true
            return "\u{1b}[\(rows);1H:"
        case .char("h"), .left:
            viCol = max(viCol - 1, 0)
            return "\u{1b}[1;\(viCol + 1)H"
        case .char("l"), .right:
            viCol = min(viCol + 1, max(viLine.count - 1, 0))
            return "\u{1b}[1;\(viCol + 1)H"
        default:
            return ""
        }
    }
}
