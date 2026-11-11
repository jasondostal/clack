// The client's copies of the server's screen: what the app is showing, and the older
// screens a server diff may be based on.
//
// Protocol facts relied on:
// - A host diff is a HostMessage: an optional EchoAck, an optional Resize (the server's
//   screen size changed; it comes before the bytes), then HostBytes: terminal output
//   that turns the old screen, exactly as the server's model has it, into the new one.
// - The server may base a diff on any host state it has sent from its throwaway_num
//   onwards. In practice it uses the newest state it assumes we hold, or our last
//   ACKED state (a "prospective resend" when that diff is small). States older than
//   throwaway_num will never be referenced again.
// - Besides cell contents, the server's display code keeps these terminal modes in step
//   on the client: window title and icon name (OSC 0, 1, 2), reverse video (?5), cursor
//   visibility (?25), bracketed paste (?2004), mouse reporting (one of ?1000, ?1001,
//   ?1002, ?1003), focus events (?1004) and mouse encoding (one of ?1005, ?1006, ?1015).
//   It sets a scroll region only inside a frame and resets it before the frame ends, and
//   never uses origin mode, the alternate screen, saved cursors or character-set
//   switching. So cells, cursor position (including a pending wrap), pen and those modes
//   are all of the client terminal's state that the next diff depends on.
//
// Design (ours). A client that holds only the screen it shows can only apply a diff
// whose base is that screen. With immediate acks the server's prospective resends are
// based on our PREVIOUS state whenever a frame leaves the server before our ack of the
// last one arrives: on a slow link, most frames while output is flowing.
//
// SwiftTerm cannot copy a terminal, so we build the copy primitive ourselves: "repair
// bytes" from terminal A to terminal B rewrite every cell that differs (with its exact
// SGR, minding wide characters), then which rows continue the row above (the terminal's
// soft-wrap flags, which copy/paste, reflow on resize and the prediction engine's line
// model read: set the way mosh-server sets them, by writing the row above's last cell and
// letting the terminal autowrap; cleared by a line feed into the row, which ends a soft
// wrap), then the modes above, the cursor (re-creating a pending wrap) and the pen.
// Repairing a blank terminal into B is a clone of B.
//
// We keep:
//   display  a headless SwiftTerm fed exactly the bytes the app's terminal is fed, so it
//            is the app's screen and the newest state (and the truth predictions compare
//            against);
//   base     a headless SwiftTerm at host state `baseNum`, fed only server bytes, kept
//            at the server's throwaway_num;
//   tree     every state received after baseNum, as (parent state, diff).
// A diff based on the newest state goes to the app unchanged (the normal path). A diff
// based on another held state is applied to a clone of base with the path from base
// replayed onto it; the app gets repair bytes from display to that result. When
// throwaway_num moves, base replays the path to it and the tree keeps only its
// descendants.

import Foundation
import SwiftTerm

final class HostScreens {
    struct Stats {
        /// Diffs applied on top of an older state, with repair bytes sent to the app.
        var repairs = 0
        var repairBytes = 0
        /// Repairs after which display did not equal the exact state (should stay 0).
        var repairMismatches = 0
    }

    private let delegate = SilentTerminalDelegate()
    /// The app's screen, as far as server bytes go.
    let display: Terminal
    private var displayModes = TerminalModes()
    private var base: Terminal
    private var baseModes = TerminalModes()
    private(set) var baseNum: UInt64 = 0
    private var tree: [UInt64: (parent: UInt64, host: [HostInstruction])] = [:]
    private(set) var newest: UInt64 = 0
    /// False = hold only the newest state (the pre-existing behaviour), for comparison.
    let holdOlderStates: Bool
    /// After a local resize the app's terminal and ours were resized at different points
    /// in the byte stream; repairs wait until the server's redraw for the new size.
    private var displayTrusted = true
    private(set) var stats = Stats()

    static let maxHeld = 64

    init(cols: Int, rows: Int, holdOlderStates: Bool = true) {
        self.holdOlderStates = holdOlderStates
        display = Self.makeTerminal(cols: cols, rows: rows, delegate: delegate)
        base = Self.makeTerminal(cols: cols, rows: rows, delegate: delegate)
    }

    private static func makeTerminal(cols: Int, rows: Int, delegate: TerminalDelegate) -> Terminal {
        var options = TerminalOptions(cols: max(cols, 1), rows: max(rows, 1), scrollback: 0)
        options.termName = "xterm-256color"
        return Terminal(delegate: delegate, options: options)
    }

    // MARK: Which diffs we can take

    func holds(_ num: UInt64) -> Bool {
        if num == newest { return true }
        guard holdOlderStates, displayTrusted else { return false }
        return num == baseNum || tree[num] != nil
    }

    var heldCount: Int { tree.count + 1 }

    // MARK: Applying

    /// Bytes from us (not the server) that the app's terminal is also fed.
    func feedLocal(_ bytes: Data) {
        Self.feed(display, &displayModes, bytes)
        if holdOlderStates { Self.feed(base, &baseModes, bytes) }
    }

    /// Applies host diff `old -> new` (caller checked `holds(old)`); returns the bytes for
    /// the app's terminal.
    func apply(old: UInt64, new: UInt64, host: [HostInstruction]) -> Data {
        if old == newest {
            let bytes = Self.hostBytes(host)
            Self.feed(display, &displayModes, bytes)
            for case .resize(let w, let h) in host where Int(w) == display.cols && Int(h) == display.rows {
                displayTrusted = true
            }
            newest = new
            if holdOlderStates {
                tree[new] = (old, host)
                trim()
            }
            return bytes
        }
        // Based on another state we hold: rebuild it from base, apply, repair the display.
        var (exact, exactModes) = clone(base, baseModes)
        for step in path(to: old) { Self.apply(step, to: exact, &exactModes) }
        Self.apply(host, to: exact, &exactModes)
        tree[new] = (old, host)
        newest = new
        trim()
        let repair = Self.repairBytes(from: display, displayModes, to: exact, exactModes)
        Self.feed(display, &displayModes, repair)
        stats.repairs += 1
        stats.repairBytes += repair.count
        if display.cols != exact.cols || display.rows != exact.rows {
            // The server's size differs from the app's (a resize in flight): the repair
            // covered what fits; no more repairs until the server's redraw for our size.
            displayTrusted = false
        } else if Self.firstDifference(display, displayModes, exact, exactModes) != nil {
            stats.repairMismatches += 1
        }
        return repair
    }

    /// The server will not refer to states older than `num` again. Every state numbered
    /// `num` or later stays held (siblings included: the server may diff against any
    /// state it sent from throwaway_num on), so base moves to their deepest common
    /// ancestor and the tree keeps only the paths to them.
    func forget(before num: UInt64) {
        guard holdOlderStates, num > baseNum else { return }
        let needed = tree.keys.filter { $0 >= num }
        guard !needed.isEmpty else { return }
        let paths = needed.map { ancestry(of: $0) }
        var common = paths[0]
        for p in paths.dropFirst() {
            var n = 0
            while n < common.count, n < p.count, common[n] == p[n] { n += 1 }
            common = Array(common.prefix(n))
        }
        guard let target = common.last, target != baseNum else { return }
        for step in path(to: target) { Self.apply(step, to: base, &baseModes) }
        baseNum = target
        let keep = Set(paths.flatMap { $0.dropFirst(common.count) })
        tree = tree.filter { keep.contains($0.key) && $0.key != baseNum }
    }

    /// States from base (exclusive) to `num` (inclusive), oldest first.
    private func ancestry(of num: UInt64) -> [UInt64] {
        var nums: [UInt64] = []
        var at = num
        while at != baseNum, let entry = tree[at] {
            nums.append(at)
            at = entry.parent
        }
        return nums.reversed()
    }

    /// The app resized its terminal (and we asked the server to follow).
    func resizeDisplay(cols: Int, rows: Int) {
        guard cols != display.cols || rows != display.rows else { return }
        display.resize(cols: max(cols, 1), rows: max(rows, 1))
        displayTrusted = false
    }

    /// The diffs from base to `num`, in order.
    private func path(to num: UInt64) -> [[HostInstruction]] {
        var steps: [[HostInstruction]] = []
        var at = num
        while at != baseNum, let entry = tree[at] {
            steps.append(entry.host)
            at = entry.parent
        }
        return steps.reversed()
    }

    /// Keeps only states descending from base.
    private func prune() {
        var keep: [UInt64: Bool] = [baseNum: true]
        func descends(_ num: UInt64) -> Bool {
            if let known = keep[num] { return known }
            guard let parent = tree[num]?.parent, parent < num else { keep[num] = false; return false }
            let result = descends(parent)
            keep[num] = result
            return result
        }
        tree = tree.filter { descends($0.key) && $0.key != baseNum }
    }

    private func trim() {
        guard tree.count > Self.maxHeld else { return }
        // Move base along the newest state's ancestry until few enough are held.
        var ancestry: [UInt64] = []
        var at = newest
        while at != baseNum, let entry = tree[at] { ancestry.append(at); at = entry.parent }
        ancestry.reverse()
        let target = ancestry[max(0, ancestry.count - Self.maxHeld / 2)]
        let before = Set(tree.keys)
        forget(before: target)
        if tree.count > Self.maxHeld {
            // Siblings pile up only if throwaway never moves; keep the newest ones.
            for key in tree.keys.sorted().prefix(tree.count - Self.maxHeld) where key != newest { tree.removeValue(forKey: key) }
            prune()
        }
        if let dropped = before.subtracting(tree.keys).subtracting([baseNum]).max() { trimmedUpTo = max(trimmedUpTo, dropped) }
    }

    /// The newest state dropped to keep the tree small although the server had not said
    /// it would not refer to it again (0: none). A snapshot holds every state the server
    /// may diff against only while this is below the server's throwaway_num.
    private(set) var trimmedUpTo: UInt64 = 0

    // MARK: Resuming (see Resume.swift)

    struct Snapshot: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var num: UInt64
            var parent: UInt64
            /// HostMessage encoding.
            var host: Data
        }
        /// The base state's terminal size, number, and the bytes that turn a blank terminal
        /// into it (cells, wraps, modes, cursor, pen).
        var cols: Int
        var rows: Int
        var baseNum: UInt64
        var base: Data
        var tree: [Entry]
        var newest: UInt64
    }

    func snapshot() -> Snapshot {
        let blank = Self.makeTerminal(cols: base.cols, rows: base.rows, delegate: delegate)
        let bytes = Self.repairBytes(from: blank, TerminalModes(), to: base, baseModes)
        let entries = tree.keys.sorted().map { num in
            Snapshot.Entry(num: num, parent: tree[num]!.parent, host: HostMessage.encode(tree[num]!.host))
        }
        return Snapshot(cols: base.cols, rows: base.rows, baseNum: baseNum, base: bytes, tree: entries, newest: newest)
    }

    /// Resets any terminal that only ever received mosh output (or a fresh one) to a blank
    /// screen in the default modes, ready for repair bytes from a blank terminal.
    static let resetForRestore: Data = {
        let modes = TerminalModes.tracked.subtracting([25]).sorted().map { "\u{1b}[?\($0)l" }.joined()
        return Data(("\u{1b}[0m\u{1b}[r\u{1b}[H\u{1b}[2J" + modes + "\u{1b}[?25h\u{1b}]0;\u{07}").utf8)
    }()

    /// The held states of `snapshot`, with the app's terminal `cols` x `rows`. The app gets
    /// `restoreBytes`: they take its terminal (fresh, or one that only showed mosh output)
    /// to the newest state; our display is fed the same.
    init(restoring snapshot: Snapshot, cols: Int, rows: Int) throws {
        holdOlderStates = true
        display = Self.makeTerminal(cols: cols, rows: rows, delegate: delegate)
        base = Self.makeTerminal(cols: snapshot.cols, rows: snapshot.rows, delegate: delegate)
        Self.feed(base, &baseModes, snapshot.base)
        baseNum = snapshot.baseNum
        for entry in snapshot.tree {
            tree[entry.num] = (entry.parent, try HostMessage.decode(entry.host))
        }
        newest = snapshot.newest
        guard newest == baseNum || tree[newest] != nil else { throw ResumeSnapshotError.inconsistent("newest state not held") }
        var (exact, exactModes) = clone(base, baseModes)
        for step in path(to: newest) { Self.apply(step, to: exact, &exactModes) }
        Self.feed(display, &displayModes, Self.resetForRestore)
        let repair = Self.repairBytes(from: display, displayModes, to: exact, exactModes)
        Self.feed(display, &displayModes, repair)
        restoreBytes = Self.resetForRestore + repair
        displayTrusted = exact.cols == cols && exact.rows == rows
    }

    /// What to feed the app's terminal first after a restore (empty otherwise).
    private(set) var restoreBytes = Data()

    private static func apply(_ host: [HostInstruction], to terminal: Terminal, _ modes: inout TerminalModes) {
        for instruction in host {
            switch instruction {
            case .resize(let w, let h):
                if Int(w) != terminal.cols || Int(h) != terminal.rows { terminal.resize(cols: max(Int(w), 1), rows: max(Int(h), 1)) }
            case .hostBytes(let bytes):
                feed(terminal, &modes, bytes)
            case .echoAck:
                break
            }
        }
    }

    private static func feed(_ terminal: Terminal, _ modes: inout TerminalModes, _ bytes: Data) {
        guard !bytes.isEmpty else { return }
        let array = [UInt8](bytes)
        modes.scan(array)
        terminal.feed(byteArray: array)
    }

    static func hostBytes(_ host: [HostInstruction]) -> Data {
        var out = Data()
        for case .hostBytes(let bytes) in host { out.append(bytes) }
        return out
    }

    /// A new terminal in the same state as `terminal` (by everything diffs depend on).
    private func clone(_ terminal: Terminal, _ modes: TerminalModes) -> (Terminal, TerminalModes) {
        let copy = Self.makeTerminal(cols: terminal.cols, rows: terminal.rows, delegate: delegate)
        var copyModes = TerminalModes()
        Self.feed(copy, &copyModes, Self.repairBytes(from: copy, copyModes, to: terminal, modes))
        return (copy, copyModes)
    }

    // MARK: Repair bytes

    private struct CellKey: Equatable {
        var text: String
        var attribute: Attribute
        var width: Int8
    }

    private static func cell(_ t: Terminal, _ col: Int, _ row: Int) -> CellKey {
        guard let data = t.getCharData(col: col, row: row) else { return CellKey(text: " ", attribute: .empty, width: 1) }
        var text = data.getText()
        if text.isEmpty || text == "\u{0}" { text = " " }
        return CellKey(text: text, attribute: data.attribute, width: data.width)
    }

    /// Bytes that turn terminal `a` (in `aModes`) into `b`: cells, modes, cursor and pen.
    static func repairBytes(from a: Terminal, _ aModes: TerminalModes, to b: Terminal, _ bModes: TerminalModes) -> Data {
        var out = "\u{1b}[0m"
        var pen = Attribute.empty
        let cols = min(a.cols, b.cols), rows = min(a.rows, b.rows)
        for row in 0..<rows {
            var col = 0
            while col < cols {
                if cell(b, col, row) == cell(a, col, row) { col += 1; continue }
                // A changed span, widened so no wide character on either side is cut.
                var start = col
                while start > 0 && (cell(b, start, row).width == 0 || cell(a, start, row).width == 0) { start -= 1 }
                var end = col
                while end + 1 < cols && (cell(b, end + 1, row) != cell(a, end + 1, row)
                                         || cell(b, end + 1, row).width == 0 || cell(a, end + 1, row).width == 0) {
                    end += 1
                }
                out += "\u{1b}[\(row + 1);\(start + 1)H"
                var c = start
                while c <= end {
                    let want = cell(b, c, row)
                    if want.width == 0 { c += 1; continue }
                    if want.attribute != pen {
                        out += want.attribute.sgrSequence
                        pen = want.attribute
                    }
                    out += want.text
                    c += max(Int(want.width), 1)
                }
                col = end + 1
            }
        }
        // Rows that continue the row above (soft wraps). Escape sequences cannot set the
        // flag; the terminal sets it when it autowraps, so write the last cell of the row
        // above and then the row's first cell, as mosh-server does for wrapped rows. A
        // line feed into a row clears it. Row 0's flag (a wrap from scrollback) is left.
        for row in 1..<rows {
            let want = isWrapped(b, row), have = isWrapped(a, row)
            guard want != have else { continue }
            if !want {
                out += "\u{1b}[\(row);1H\n"
                continue
            }
            let lastStart = cols >= 2 && cell(b, cols - 1, row - 1).width == 0 ? cols - 2 : cols - 1
            out += "\u{1b}[\(row);\(lastStart + 1)H"
            for c in [lastStart, 0].map({ ($0, $0 == 0 ? row : row - 1) }) {
                let want = cell(b, c.0, c.1)
                if want.attribute != pen { out += want.attribute.sgrSequence; pen = want.attribute }
                out += want.width == 0 ? " " : want.text
            }
        }
        out += aModes.transition(to: bModes)
        let cursor = b.getCursorLocation()
        if cursor.x >= cols, cursor.y < rows {
            // Pending wrap: the cursor sits past the last column after writing it. Rewrite
            // the character covering the last column (a wide one starts a column earlier).
            let startCol = cols >= 2 && cell(b, cols - 1, cursor.y).width == 0 ? cols - 2 : cols - 1
            let last = cell(b, startCol, cursor.y)
            out += "\u{1b}[\(cursor.y + 1);\(startCol + 1)H"
            if last.attribute != pen { out += last.attribute.sgrSequence; pen = last.attribute }
            out += last.text
        } else {
            out += "\u{1b}[\(min(cursor.y, rows - 1) + 1);\(min(cursor.x, cols - 1) + 1)H"
        }
        let finalPen = b.currentAttribute
        if finalPen != pen { out += finalPen.sgrSequence }
        return Data(out.utf8)
    }

    private static func isWrapped(_ t: Terminal, _ row: Int) -> Bool { t.getLine(row: row)?.isWrapped == true }

    /// The first difference between two terminals, by everything diffs depend on.
    static func firstDifference(_ a: Terminal, _ aModes: TerminalModes, _ b: Terminal, _ bModes: TerminalModes) -> String? {
        guard a.cols == b.cols, a.rows == b.rows else { return "size \(a.cols)x\(a.rows) vs \(b.cols)x\(b.rows)" }
        // mosh-server never switches the client's buffer; if something did, we cannot copy it.
        if a.isCurrentBufferAlternate != b.isCurrentBufferAlternate { return "alternate buffer" }
        for row in 0..<a.rows {
            for col in 0..<a.cols where cell(a, col, row) != cell(b, col, row) {
                return "cell \(col),\(row): \(cell(a, col, row)) vs \(cell(b, col, row))"
            }
        }
        for row in 1..<max(a.rows, 1) where isWrapped(a, row) != isWrapped(b, row) {
            return "row \(row) wrapped \(isWrapped(a, row)) vs \(isWrapped(b, row))"
        }
        let p = a.getCursorLocation(), q = b.getCursorLocation()
        if p.x != q.x || p.y != q.y { return "cursor \(p) vs \(q)" }
        if a.currentAttribute != b.currentAttribute { return "pen \(a.currentAttribute) vs \(b.currentAttribute)" }
        if aModes != bModes { return "modes \(aModes.summary) vs \(bModes.summary)" }
        return nil
    }

    /// For tests: rebuilds state `num` independently and compares the display with it.
    func displayDifference(fromState num: UInt64? = nil) -> String? {
        var (exact, exactModes) = clone(base, baseModes)
        for step in path(to: num ?? newest) { Self.apply(step, to: exact, &exactModes) }
        return Self.firstDifference(display, displayModes, exact, exactModes)
    }

    func screenRow(_ row: Int) -> String { (0..<display.cols).map { Self.cell(display, $0, row).text }.joined() }

    /// For tests: a clone of the display, compared with the display.
    func cloneDifference() -> String? {
        let (copy, copyModes) = clone(display, displayModes)
        return Self.firstDifference(display, displayModes, copy, copyModes)
    }
}

/// The terminal modes the server keeps in step on the client (see the header), read off
/// the byte stream because SwiftTerm does not expose all of them.
struct TerminalModes: Equatable {
    private(set) var privateModes: Set<Int> = [25]
    private(set) var title = ""
    private(set) var iconName = ""

    static let tracked: Set<Int> = [1, 5, 25, 1000, 1001, 1002, 1003, 1004, 1005, 1006, 1015, 2004]
    static let groups: [Set<Int>] = [[1000, 1001, 1002, 1003], [1005, 1006, 1015]]

    private enum State: Equatable { case ground, esc, csi, osc, oscEsc }
    private var state: State = .ground
    private var buffer: [UInt8] = []

    static func == (a: TerminalModes, b: TerminalModes) -> Bool {
        a.privateModes == b.privateModes && a.title == b.title && a.iconName == b.iconName
    }

    var summary: String { "modes \(privateModes.sorted()) title \(title.debugDescription) icon \(iconName.debugDescription)" }

    mutating func scan(_ bytes: [UInt8]) {
        for byte in bytes {
            switch state {
            case .ground:
                if byte == 0x1b { state = .esc }
            case .esc:
                buffer.removeAll()
                state = byte == UInt8(ascii: "[") ? .csi : byte == UInt8(ascii: "]") ? .osc : (byte == 0x1b ? .esc : .ground)
            case .csi:
                if (0x40...0x7e).contains(byte) {
                    finishCSI(final: byte)
                    state = .ground
                } else if buffer.count < 64 {
                    buffer.append(byte)
                }
            case .osc:
                if byte == 0x07 { finishOSC(); state = .ground }
                else if byte == 0x1b { state = .oscEsc }
                else if buffer.count < 4096 { buffer.append(byte) }
            case .oscEsc:
                if byte == UInt8(ascii: "\\") { finishOSC() }
                state = byte == 0x1b ? .esc : .ground
            }
        }
    }

    private mutating func finishCSI(final: UInt8) {
        guard final == UInt8(ascii: "h") || final == UInt8(ascii: "l"), buffer.first == UInt8(ascii: "?") else { return }
        let set = final == UInt8(ascii: "h")
        for part in String(decoding: buffer.dropFirst(), as: UTF8.self).split(separator: ";") {
            guard let mode = Int(part), Self.tracked.contains(mode) else { continue }
            if set {
                for group in Self.groups where group.contains(mode) { privateModes.subtract(group) }
                privateModes.insert(mode)
            } else {
                privateModes.remove(mode)
            }
        }
    }

    private mutating func finishOSC() {
        let text = String(decoding: buffer, as: UTF8.self)
        guard let semicolon = text.firstIndex(of: ";") else { return }
        let value = String(text[text.index(after: semicolon)...])
        switch text[..<semicolon] {
        case "0": title = value; iconName = value
        case "1": iconName = value
        case "2": title = value
        default: break
        }
    }

    /// Escape sequences that take a terminal in `self`'s modes to `target`'s.
    func transition(to target: TerminalModes) -> String {
        var out = ""
        for mode in privateModes.subtracting(target.privateModes).sorted() { out += "\u{1b}[?\(mode)l" }
        for mode in target.privateModes.subtracting(privateModes).sorted() { out += "\u{1b}[?\(mode)h" }
        if target.title != title || target.iconName != iconName {
            if target.title == target.iconName {
                out += "\u{1b}]0;\(target.title)\u{07}"
            } else {
                out += "\u{1b}]1;\(target.iconName)\u{07}\u{1b}]2;\(target.title)\u{07}"
            }
        }
        return out
    }
}

final class SilentTerminalDelegate: TerminalDelegate {
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
    func setTerminalTitle(source: Terminal, title: String) {}
}
