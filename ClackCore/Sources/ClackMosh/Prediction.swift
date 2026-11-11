// Predictive local echo: show what typed keys will do before the server's screen says so.
//
// Protocol and behaviour facts relied on:
// - The host stream carries an "echo ack": the newest user-stream state number that the
//   server received at least 50 ms ago (only states that contained user input count).
//   By the time a host state carrying echo ack N arrives, any echo of input in user
//   states <= N that the remote program was going to show quickly is on that screen.
//   So a prediction made for input travelling in user state F is judged once the echo
//   ack reaches F: correct if the screen shows it, wrong otherwise. Before that it is
//   pending.
// - Every server instruction also carries ack_num, the newest user state the server had
//   received when it sent that frame; a screen cannot reflect input it has not received.
// - Confidence comes in epochs: predictions are made in the current epoch and shown
//   only once some prediction of that epoch has been confirmed by the server. Anything
//   the engine cannot model (control characters, newline, unknown escape sequences, a
//   wrong prediction) starts a new epoch, so after Enter, in a password prompt (the
//   server never echoes, so nothing is ever confirmed) or when a full-screen program
//   takes over, predictions stay hidden until the server confirms one again. A
//   correct prediction that matches what the cell already held earns no credit, and
//   nor does a predicted blank.
// - The reference client's adaptive display shows predictions when its send interval
//   (SRTT/2, clamped to 20..250 ms) exceeds 30 ms and hides them again at <= 20 ms
//   (only when none is showing): SRTT above 60 ms on, at or below 40 ms off. It
//   underlines them above an interval of 80 ms and stops at <= 50 ms: SRTT above
//   160 ms on, at or below 100 ms off. A prediction pending for 250 ms shows
//   predictions regardless of SRTT, one pending for 5 s also underlines them; ten
//   quick confirmations (under 250 ms, at least 150 ms apart) undo that.
// - Our terminal is kept in application-cursor-key mode, so arrows arrive as ESC O C/D
//   (and ESC [ C/D is treated the same).
//
// Design (ours; the reference engine is broader, see the report for what we leave out):
// Predictions are an overlay. They never touch the terminal that server diffs are
// applied to; the engine only reads it. Only a "run" of typing on one row is predicted:
// printable ASCII at the end of the line (all cells from the cursor to the right
// margin blank), backspace over characters typed in this run (also at the end of the
// line), and left/right arrows within what was typed. Never in the last column, never
// across a newline. Any other input is a barrier: no prediction until the server's
// echo ack covers it, and the run's predictions are dropped as soon as a screen
// arrives from a server that has received the barrier input. A pending prediction is
// also dropped (and counted wrong) the moment the cell's truth changes to something
// other than what we predicted, the cursor leaves the run's row or span, or the text
// left of the run changes; so a stale prediction never sits on top of a screen that
// moved under it.

import Foundation
import SwiftTerm

/// When to show predicted keystrokes.
public enum PredictionDisplay: String, Sendable, Codable, CaseIterable {
    /// Whenever the server has confirmed a prediction in the current context.
    case always
    /// Like `always`, but only while the link is slow (see `MoshTransport.predictions`).
    case adaptive
    /// Never predict.
    case never
}

/// What to draw over the terminal: predicted cells and where the cursor should appear.
/// Coordinates are zero-based on the live screen (row 0 = top visible row when the
/// terminal is not scrolled back), the same space as SwiftTerm's `getCursorLocation()`.
public struct PredictionOverlay: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        public var row: Int
        public var col: Int
        /// One printable character, or " " for a predicted erase.
        public var text: String
        /// Draw underlined: a prediction the server has not confirmed yet, on a slow link.
        public var flagged: Bool
    }

    public struct Position: Equatable, Sendable {
        public var row: Int
        public var col: Int
    }

    public var cells: [Cell]
    /// Draw the cursor here instead of where the terminal has it. nil = the terminal's.
    public var cursor: Position?
    /// The overlay is valid for the screen after the app has fed this many `.output`
    /// events into its terminal; until then keep drawing the previous overlay.
    public var afterOutput: Int
    /// How many `resize` calls the transport had taken when this overlay was made.
    /// The app's terminal is resized locally before the transport hears of it, so an
    /// overlay made before the transport took the app's latest resize was laid out for
    /// a screen of another size: draw only when this equals the number of resizes the
    /// app has asked for.
    public var afterResizes: Int = 0

    public var isEmpty: Bool { cells.isEmpty && cursor == nil }

    public static let empty = PredictionOverlay(cells: [], cursor: nil, afterOutput: 0)
}

final class PredictionEngine {
    struct Stats {
        var predicted = 0
        var confirmed = 0
        var wrong = 0
        var barriers = 0
    }

    static let srttShowAbove = 60.0
    static let srttHideAtOrBelow = 40.0
    static let srttFlagAbove = 160.0
    static let srttUnflagAtOrBelow = 100.0
    static let glitchThreshold: UInt64 = 250
    static let glitchFlagThreshold: UInt64 = 5000
    static let glitchRepairCount = 10
    static let glitchRepairInterval: UInt64 = 150

    var mode: PredictionDisplay = .adaptive {
        didSet { if mode == .never { run = nil } }
    }
    private(set) var stats = Stats()

    private struct PendingCell {
        var text: String
        /// Truth values that mean "not there yet": what the cell held, and our earlier
        /// predictions for it in this run.
        var allowed: [String]
        var frame: UInt64
        var madeAt: UInt64
    }

    private struct Run {
        var row: Int
        var cols: Int
        var rows: Int
        var startCol: Int
        var endCol: Int
        var highCol: Int
        var cursorCol: Int
        var cursorFrame: UInt64?
        var epoch: UInt64
        var prefix: String
        var cells: [Int: PendingCell] = [:]
    }

    private var run: Run?
    private var epoch: UInt64 = 1
    private var confirmedEpoch: UInt64 = 0
    /// No predictions until the echo ack reaches this user state.
    private var blockedUntilEcho: UInt64?
    /// Drop the run once a screen from a server that has this user state arrives.
    private var retireAtServerAck: UInt64?
    private var lastTypedFrame: UInt64 = 0
    private var serverAck: UInt64 = 0
    private(set) var echoAck: UInt64 = 0

    private var srttTrigger = false
    private var flagging = false
    private var glitchTrigger = 0
    private var lastQuickConfirmation: UInt64 = 0

    // MARK: Inputs

    private enum Key { case printable(Character), backspace, left, right, other }

    /// Keys typed by the user, travelling in user-stream state `frame`.
    func userInput(_ bytes: Data, frame: UInt64, truth: Terminal, now: UInt64) {
        guard mode != .never else { return }
        lastTypedFrame = max(lastTypedFrame, frame)
        for key in Self.parse(bytes) {
            if let blocked = blockedUntilEcho {
                blockedUntilEcho = max(blocked, frame)
                continue
            }
            switch key {
            case .printable(let ch): typed(ch, frame: frame, truth: truth, now: now)
            case .backspace: backspace(frame: frame, truth: truth, now: now)
            case .left: moveCursor(-1, frame: frame)
            case .right: moveCursor(1, frame: frame)
            case .other: barrier(frame)
            }
        }
    }

    /// A resize travels in user state `frame`: everything we predicted is moot.
    func resized(frame: UInt64) {
        lastTypedFrame = max(lastTypedFrame, frame)
        run = nil
        barrier(frame)
    }

    /// A new host state was applied to `truth`.
    func hostStateApplied(serverAck: UInt64, echoAck: UInt64?, truth: Terminal, now: UInt64) {
        self.serverAck = max(self.serverAck, serverAck)
        if let echoAck { self.echoAck = max(self.echoAck, echoAck) }
        if let retire = retireAtServerAck, self.serverAck >= retire {
            run = nil
            retireAtServerAck = nil
        }
        if let blocked = blockedUntilEcho, self.echoAck >= blocked {
            blockedUntilEcho = nil
            run = nil
        }
        validate(truth: truth, now: now)
    }

    func updateRTT(srtt: Double) {
        if srtt > Self.srttShowAbove {
            srttTrigger = true
        } else if srttTrigger && srtt <= Self.srttHideAtOrBelow && !hasPending {
            srttTrigger = false
        }
        if srtt > Self.srttFlagAbove {
            flagging = true
        } else if srtt <= Self.srttUnflagAtOrBelow {
            flagging = false
        }
    }

    /// Timing-based triggers (long-pending predictions).
    func tick(now: UInt64) {
        guard let run else { return }
        for cell in run.cells.values {
            let age = now >= cell.madeAt ? now - cell.madeAt : 0
            if age >= Self.glitchFlagThreshold {
                glitchTrigger = Self.glitchRepairCount * 2
            } else if age >= Self.glitchThreshold && glitchTrigger < Self.glitchRepairCount {
                glitchTrigger = Self.glitchRepairCount
            }
        }
    }

    /// When `tick` next has something to decide, if ever.
    func nextDeadline(now: UInt64) -> UInt64? {
        guard let run, !run.cells.isEmpty, glitchTrigger < Self.glitchRepairCount * 2 else { return nil }
        var best: UInt64?
        for cell in run.cells.values {
            for limit in [Self.glitchThreshold, Self.glitchFlagThreshold] {
                let at = cell.madeAt + limit
                if at > now, best.map({ at < $0 }) ?? true { best = at }
            }
        }
        return best
    }

    // MARK: Output

    var hasPending: Bool { !(run?.cells.isEmpty ?? true) }

    private var showing: Bool {
        switch mode {
        case .never: return false
        case .always: return true
        case .adaptive: return srttTrigger || glitchTrigger > 0
        }
    }

    func overlay(truth: Terminal, afterOutput: Int) -> PredictionOverlay {
        guard let run, showing, run.epoch <= confirmedEpoch else {
            return PredictionOverlay(cells: [], cursor: nil, afterOutput: afterOutput)
        }
        let underline = flagging || glitchTrigger > Self.glitchRepairCount
        let cells = run.cells.sorted { $0.key < $1.key }.map { col, cell in
            let blankOverBlank = cell.text == " " && Self.text(truth, col, run.row) == " "
            return PredictionOverlay.Cell(row: run.row, col: col, text: cell.text, flagged: underline && !blankOverBlank)
        }
        var cursor: PredictionOverlay.Position?
        let actual = truth.getCursorLocation()
        if run.cursorFrame != nil, actual.x != run.cursorCol || actual.y != run.row {
            cursor = PredictionOverlay.Position(row: run.row, col: run.cursorCol)
        }
        return PredictionOverlay(cells: cells, cursor: cursor, afterOutput: afterOutput)
    }

    /// Pending predictions, for tests: position, text, the user state their input
    /// travels in, and whether the cell held an earlier prediction of ours.
    var debugCells: [(row: Int, col: Int, text: String, frame: UInt64, overwrites: Bool)] {
        guard let run else { return [] }
        return run.cells.map { (run.row, $0.key, $0.value.text, $0.value.frame, $0.value.allowed.count > 1) }
    }

    // MARK: Prediction

    private func startRun(truth: Terminal) -> Bool {
        if run != nil { return true }
        let cursor = truth.getCursorLocation()
        guard cursor.y >= 0, cursor.y < truth.rows, cursor.x >= 0, cursor.x < truth.cols else { return false }
        run = Run(row: cursor.y, cols: truth.cols, rows: truth.rows, startCol: cursor.x, endCol: cursor.x,
                  highCol: cursor.x, cursorCol: cursor.x, cursorFrame: nil, epoch: epoch,
                  prefix: Self.rowText(truth, cursor.y, upTo: cursor.x))
        return true
    }

    /// True when nothing but blanks (or predicted blanks) lies from `col` to the margin.
    private func atEndOfLine(_ run: Run, from col: Int, truth: Terminal) -> Bool {
        guard col < run.cols else { return true }
        for c in col..<run.cols {
            if let cell = run.cells[c] {
                if cell.text != " " { return false }
            } else if Self.text(truth, c, run.row) != " " {
                return false
            }
        }
        return true
    }

    private func typed(_ ch: Character, frame: UInt64, truth: Terminal, now: UInt64) {
        guard startRun(truth: truth), var run else { return barrier(frame) }
        let col = run.cursorCol
        guard col < run.cols - 1, atEndOfLine(run, from: col, truth: truth) else { return barrier(frame) }
        var cell = run.cells[col] ?? PendingCell(text: "", allowed: [Self.text(truth, col, run.row)], frame: frame, madeAt: now)
        if !cell.text.isEmpty { cell.allowed.append(cell.text) }
        cell.text = String(ch)
        cell.frame = frame
        cell.madeAt = now
        run.cells[col] = cell
        run.cursorCol = col + 1
        run.endCol = max(run.endCol, col + 1)
        run.highCol = max(run.highCol, run.cursorCol)
        run.cursorFrame = frame
        self.run = run
        stats.predicted += 1
    }

    private func backspace(frame: UInt64, truth: Terminal, now: UInt64) {
        guard var run, run.cursorCol > run.startCol, atEndOfLine(run, from: run.cursorCol, truth: truth) else {
            return barrier(frame)
        }
        let col = run.cursorCol - 1
        var cell = run.cells[col] ?? PendingCell(text: "", allowed: [Self.text(truth, col, run.row)], frame: frame, madeAt: now)
        if !cell.text.isEmpty { cell.allowed.append(cell.text) }
        cell.text = " "
        cell.frame = frame
        cell.madeAt = now
        run.cells[col] = cell
        run.cursorCol = col
        run.endCol = col
        run.cursorFrame = frame
        self.run = run
        stats.predicted += 1
    }

    private func moveCursor(_ delta: Int, frame: UInt64) {
        guard var run else { return barrier(frame) }
        let target = run.cursorCol + delta
        guard target >= run.startCol, target <= run.endCol else { return barrier(frame) }
        run.cursorCol = target
        run.cursorFrame = frame
        self.run = run
    }

    private func barrier(_ frame: UInt64) {
        stats.barriers += 1
        if run != nil && retireAtServerAck == nil { retireAtServerAck = frame }
        blockedUntilEcho = max(blockedUntilEcho ?? 0, frame)
        epoch += 1
    }

    // MARK: Checking against the server's screen

    private func validate(truth: Terminal, now: UInt64) {
        guard var run else { return }
        let cursor = truth.getCursorLocation()
        guard truth.cols == run.cols, truth.rows == run.rows, cursor.y == run.row,
              Self.rowText(truth, run.row, upTo: run.startCol) == run.prefix
        else { return wrong() }

        for (col, cell) in run.cells {
            let actual = Self.text(truth, col, run.row)
            if actual == cell.text {
                if serverAck >= cell.frame && cell.text != " " && !cell.allowed.contains(cell.text) {
                    confirmed(epoch: run.epoch, age: now >= cell.madeAt ? now - cell.madeAt : 0, now: now)
                }
                run.cells.removeValue(forKey: col)
            } else if cell.allowed.contains(actual) {
                if echoAck >= cell.frame { return wrong() }
            } else {
                return wrong()
            }
        }
        if let frame = run.cursorFrame {
            if echoAck >= frame {
                guard cursor.x == run.cursorCol else { return wrong() }
                run.cursorFrame = nil
            } else if cursor.x < run.startCol || cursor.x > run.highCol {
                return wrong()
            }
        } else if cursor.x != run.cursorCol {
            return wrong()
        }
        self.run = run
    }

    private func confirmed(epoch: UInt64, age: UInt64, now: UInt64) {
        stats.confirmed += 1
        confirmedEpoch = max(confirmedEpoch, epoch)
        if age < Self.glitchThreshold, glitchTrigger > 0, now >= lastQuickConfirmation + Self.glitchRepairInterval {
            glitchTrigger -= 1
            lastQuickConfirmation = now
        }
    }

    private func wrong() {
        stats.wrong += 1
        run = nil
        retireAtServerAck = nil
        epoch += 1
        // The cursor is wherever the server put it; wait until the screen reflects
        // everything typed so far before predicting again.
        if lastTypedFrame > echoAck { blockedUntilEcho = max(blockedUntilEcho ?? 0, lastTypedFrame) }
    }

    // MARK: Helpers

    static func text(_ t: Terminal, _ col: Int, _ row: Int) -> String {
        guard let s = t.getText(col: col, row: row), !s.isEmpty, s != "\u{0}" else { return " " }
        return s
    }

    static func rowText(_ t: Terminal, _ row: Int, upTo col: Int) -> String {
        (0..<max(0, min(col, t.cols))).map { text(t, $0, row) }.joined()
    }

    /// Splits one chunk of user input into keys. A sequence cut off at the end of the
    /// chunk counts as "other" (SwiftTerm sends each key's bytes in one chunk).
    private static func parse(_ bytes: Data) -> [Key] {
        var keys: [Key] = []
        let b = [UInt8](bytes)
        var i = 0
        while i < b.count {
            let byte = b[i]
            switch byte {
            case 0x20...0x7e:
                keys.append(.printable(Character(UnicodeScalar(byte))))
                i += 1
            case 0x7f:
                keys.append(.backspace)
                i += 1
            case 0x1b:
                if i + 2 < b.count, b[i + 1] == UInt8(ascii: "[") || b[i + 1] == UInt8(ascii: "O") {
                    if b[i + 2] == UInt8(ascii: "C") { keys.append(.right); i += 3; continue }
                    if b[i + 2] == UInt8(ascii: "D") { keys.append(.left); i += 3; continue }
                }
                keys.append(.other)
                // Skip the rest of a CSI/SS3 sequence so its bytes are not read as text.
                i += 1
                if i < b.count, b[i] == UInt8(ascii: "[") {
                    i += 1
                    while i < b.count, !(0x40...0x7e).contains(b[i]) { i += 1 }
                    i += 1
                } else if i < b.count, b[i] == UInt8(ascii: "O") {
                    i += 2
                } else if i < b.count {
                    i += 1
                }
            case 0x80...:
                // Non-ASCII text: not predicted. Skip the whole UTF-8 sequence.
                keys.append(.other)
                i += 1
                while i < b.count, (0x80...0xbf).contains(b[i]) { i += 1 }
            default:
                keys.append(.other)
                i += 1
            }
        }
        return keys
    }
}
