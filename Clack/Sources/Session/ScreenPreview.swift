import Foundation
import SwiftTerm

/// A copy of the terminal's live screen (text, colours, styles, cursor; no scrollback),
/// kept with a suspended session so that after a cold launch the fresh terminal shows the
/// screen the user left while the session reconnects. It is only a picture: once the
/// server answers, the transport's restore output resets the terminal and redraws the
/// screen the server holds, which replaces it.
struct ScreenPreview: Codable, Equatable, Sendable {
    /// Each row's bytes: SGR changes and text, from column 0, no positioning.
    var rows: [Data]
    var cursorRow: Int
    var cursorCol: Int

    init(rows: [Data], cursorRow: Int, cursorCol: Int) {
        self.rows = rows
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
    }

    /// The live screen of `snapshot` (taken with `.history(maximumScrollbackRows: -1)`,
    /// or any region whose last rows are the live screen).
    init(_ snapshot: TerminalContentSnapshot) {
        let live = snapshot.rows.filter { $0.absoluteRow >= snapshot.liveTopRow }
        rows = live.map { Self.encode($0.cells) }
        cursorRow = max(0, snapshot.cursorRow - snapshot.liveTopRow)
        cursorCol = max(0, snapshot.cursorColumn)
    }

    /// Bytes that draw this screen in a terminal with `fittingRows` rows (all rows if nil):
    /// a terminal with fewer rows gets the top ones, moved up just enough to keep the
    /// cursor's row on screen. Autowrap is off while drawing, so a narrower terminal cuts
    /// rows off instead of wrapping them over the next.
    func bytes(fittingRows: Int? = nil) -> Data {
        var first = 0
        if let limit = fittingRows, limit > 0, rows.count > limit {
            first = min(max(0, cursorRow - limit + 1), rows.count - limit)
        }
        let shown = fittingRows.map { min(rows.count - first, max($0, 1)) } ?? rows.count
        var out = Data("\u{1b}[0m\u{1b}[?7l\u{1b}[H\u{1b}[2J".utf8)
        for (i, row) in rows[first..<(first + shown)].enumerated() {
            out.append(Data("\u{1b}[\(i + 1);1H".utf8))
            out.append(row)
            out.append(Data("\u{1b}[0m".utf8))
        }
        out.append(Data("\u{1b}[?7h\u{1b}[\(max(cursorRow - first, 0) + 1);\(cursorCol + 1)H".utf8))
        return out
    }

    // MARK: Encoding

    private static func encode(_ cells: [TerminalCellSnapshot]) -> Data {
        // Trailing cells that are blank in the default colours draw nothing.
        var end = cells.count
        while end > 0, cells[end - 1].isBlank, isPlain(cells[end - 1].attribute) { end -= 1 }
        var out = ""
        var pen = Attribute.empty
        var first = true
        for cell in cells[..<end] where cell.width != 0 {
            if first || cell.attribute != pen {
                out += sgr(cell.attribute)
                pen = cell.attribute
                first = false
            }
            out += cell.isBlank ? " " : cell.text
        }
        return Data(out.utf8)
    }

    private static func isPlain(_ attribute: Attribute) -> Bool {
        attribute.style.isEmpty && isDefault(attribute.fg) && isDefault(attribute.bg)
    }

    private static func isDefault(_ color: Attribute.Color) -> Bool {
        switch color {
        case .defaultColor, .defaultInvertedColor: return true
        case .ansi256, .trueColor: return false
        }
    }

    static func sgr(_ attribute: Attribute) -> String {
        var codes = ["0"]
        let style = attribute.style
        let pairs: [(CharacterStyle, String)] = [(.bold, "1"), (.dim, "2"), (.italic, "3"), (.underline, "4"),
                                                 (.blink, "5"), (.inverse, "7"), (.invisible, "8"), (.crossedOut, "9")]
        for (flag, code) in pairs where style.contains(flag) { codes.append(code) }
        codes += color(attribute.fg, base: 30, bright: 90, extended: 38)
        codes += color(attribute.bg, base: 40, bright: 100, extended: 48)
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }

    private static func color(_ color: Attribute.Color, base: Int, bright: Int, extended: Int) -> [String] {
        switch color {
        case .defaultColor, .defaultInvertedColor:
            return []
        case .ansi256(let code):
            if code < 8 { return ["\(base + Int(code))"] }
            if code < 16 { return ["\(bright + Int(code) - 8)"] }
            return ["\(extended)", "5", "\(code)"]
        case .trueColor(let r, let g, let b):
            return ["\(extended)", "2", "\(r)", "\(g)", "\(b)"]
        }
    }
}
