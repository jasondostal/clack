// Predictive local echo: show what typed keys will do before the server's screen says so.
//
// Protocol and behaviour facts relied on:
// - The host stream carries an "echo ack": the newest user-stream state number that the
//   server had received at least 50 ms before it built the frame (states with any user
//   instruction count, keystrokes or resizes). By the time a host state carrying echo
//   ack N arrives, any echo of input in user states <= N that the remote program was
//   going to show quickly is on that screen.
// - Every server instruction also carries ack_num, the newest user state the server had
//   received when it sent that frame; a screen cannot reflect input it has not received.
//   So for keys in states <= echo ack the screen shows their effect, for keys in states
//   > ack_num it certainly does not, and for keys in between it may or may not.
// - The reference client's prediction engine (observable rules, from its source):
//   * Confidence comes in epochs. A prediction is made in the current epoch and drawn
//     only once some prediction of that epoch (or a later one) has been confirmed by the
//     server. Control characters, escape sequences other than plain left/right arrows,
//     and a carriage return each start a new epoch; so do a wrong prediction (in a
//     confirmed epoch: everything is dropped; in a tentative one: that epoch dies).
//   * A correct prediction earns credit only if it puts a non-blank character into a
//     cell that did not already hold it.
//   * A printable character of width 1 is predicted as an insertion at the cursor: the
//     rest of the row shifts right, the cell pushed into the last column becomes
//     "unknown" and is not drawn. Backspace moves the cursor left and shifts the rest of
//     the row left (the last cells become unknown). Left/right arrows move the predicted
//     cursor within the row (anywhere except past column 0 / the last column).
//   * A character typed into the last column starts a new epoch, and the cursor is then
//     predicted at column 0 of the next row (in yet another epoch).
//   * Carriage return starts a new epoch and predicts the cursor at column 0 of the next
//     row (no scroll at the bottom row: a blank last row is predicted instead). Since
//     that epoch is tentative, nothing typed after Enter is drawn until the server
//     confirms a prediction made after it; the cursor move itself is only drawn then.
//   * Wide and other non-width-1 characters start a new epoch and are not predicted.
// - The reference client's adaptive display shows predictions when its send interval
//   (SRTT/2, clamped to 20..250 ms) exceeds 30 ms and hides them again at <= 20 ms
//   (only when none is pending): SRTT above 60 ms on, at or below 40 ms off. It
//   underlines them above an interval of 80 ms and stops at <= 50 ms: SRTT above
//   160 ms on, at or below 100 ms off. A prediction pending for 250 ms shows
//   predictions regardless of SRTT, one pending for 5 s also underlines them; ten
//   quick confirmations (under 250 ms, at least 150 ms apart) undo that.
// - Our terminal is kept in application-cursor-key mode, so arrows arrive as ESC O C/D
//   (and ESC [ C/D is treated the same).
// - bash's readline on an xterm-type terminal (observed with bash 5.2): it never leaves
//   the cursor in the pending-wrap state; when the line reaches the end of a row it
//   writes a space and a carriage return, so the cursor sits at column 0 of the next row
//   (scrolling the screen if the row was the bottom one). An insertion rewrites the rest
//   of the line and moves the cursor back; a deletion likewise; the line keeps flowing
//   across rows. Left at the start of the line and Right at its end only ring the bell.
// - mosh-server lets the client terminal really autowrap rows that wrapped on the server
//   (it writes a wrapped row's last cell and continues with the next row's first one),
//   so the client's per-row "wrapped" flags follow the server's.
//
// Design (ours; written from the facts above, not from the reference code):
// Predictions are a pure function of two things: the server's screen as last received
// (the "anchor", read off the terminal the server's diffs are applied to, never
// modified), and the keys typed since that the screen does not reflect yet. Every key
// typed is kept with the user state it travels in, and replayed onto the anchor's line as
// a line editor would apply it, giving one predicted image per key; replay stops at the
// first key we cannot model (a barrier, or an edit whose effect we cannot draw). An
// overlay is the newest image of a confirmed epoch, as the cells where it differs from the
// screen, recomputed for every new screen and checked against the screen before it is
// handed out: it can never be drawn over a screen it was not computed for.
//
// Judging a new screen: it must equal one of the images for a number of keys between
// "all keys up to the echo ack" and "all keys up to ack_num" (the smallest such number is
// taken). If it does, those keys are done, the screen is the new anchor, and the epoch
// earns credit if the screen gained a predicted non-blank character. Otherwise, unless it
// may reflect a key we could not model, the prediction was wrong: every kept key moves to
// a new, tentative epoch (and a line that changed on its own while keys were pending counts
// as wrong too). Either way the screen becomes the anchor with every key the server had
// taken as reflected; when that is a guess (keys between echo ack and ack_num), the keys
// after it are made tentative, so nothing built on the guess is drawn before a later
// screen matches an image built on it, which proves the guess. (While typing faster than
// the server's frame interval, SRTT/2, every screen is ambiguous by a key or two; without
// the guess, confidence could never come back.) So a key whose echo has arrived never has
// a prediction drawn for it, and a wrong character never outlives the server's answer.
//
// The model of a line: the rows of the cursor's logical line as one run of cells. A row
// continues the one above only if the terminal flags it as wrapped and the row above ends
// in a character (flags can be stale, and a stale flag must only make the line shorter);
// a flagged, non-blank row after a line whose last cell is blank may or may not continue
// it, so nothing is shifted across that end. Printable width-1 characters (ASCII and a
// whitelist of single-width scripts) insert at the cursor and shift the rest of the line;
// backspace deletes before the cursor and shifts the rest back; left/right move along the
// line, right only while there is text at or after the cursor, left and backspace never
// past the start of the line (the prompt's end, learnt from a line seen empty after Enter,
// Ctrl-C or Ctrl-U, else guessed from a "$ ", "# ", "% ", "> " or "❯ " near the start,
// else column 0). Cells next to a wide character are never moved. The line takes the next
// row when its text or cursor reaches the end of a row (bash's rule above), if that row is
// blank and on screen; never past the bottom of the screen (that would scroll: unmodelled).
// A typed space is invisible but counts for that rule, so the model keeps an upper bound of
// where the line ends: from a fresh line (after Enter or Ctrl-C: the visible text plus the
// spaces typed since), from the cursor after Up/Down/End/Tab, or carried from an earlier
// model of the same line (plus the characters inserted since, across keys that only move
// or delete). Without such a bound, an insertion on a line with no blank row below is not
// predicted (spaces we never saw, e.g. at the end of a recalled command, could make the
// shell scroll). Everything else is a barrier: Enter, Tab, control keys, other escape
// sequences (Up/Down, Home/End, word moves, Delete, bracketed-paste markers), wide
// characters, resizes. A barrier starts a new epoch for the keys after it, like the
// reference client; an edit we merely cannot draw (e.g. a wrap at the bottom row) does
// not, so once the screen reflects it the keys after it are drawn at once.
//
// Carriage return: the reference client's prediction (cursor to column 0 of the next row,
// tentative) is subsumed: keys typed after Enter are kept and replayed onto the first
// screen that reflects the Enter (wherever the program put the cursor, after a prompt
// too), tentatively, and the first of them the server echoes confirms the epoch, about one
// RTT after it was typed (plus the protocol's frame pacing). That is the earliest any
// client can know; the reference client's own guess is right only when nothing is printed
// before the cursor (no prompt).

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
///
/// Cells are exactly the places where the prediction differs from the screen. A cell may
/// replace a visible character (text shifted by an insertion or deletion in the middle
/// of a line); `text == " "` means paint the cell blank.
public struct PredictionOverlay: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        public var row: Int
        public var col: Int
        /// One printable character of width 1, or " " to paint the cell blank.
        public var text: String
        /// Draw underlined: a prediction the server has not confirmed yet, on a slow link.
        public var flagged: Bool
        /// The screen cell this character was moved from (by an insertion or deletion
        /// earlier on the line), whose colours and style it keeps; nil for a typed
        /// character. Drawing with the attributes of the cell to the left (the rule that
        /// predates this field) is right for typed characters and single insertions.
        public var styleFrom: Position? = nil
    }

    public struct Position: Equatable, Sendable {
        public var row: Int
        public var col: Int
    }

    public var cells: [Cell]
    /// Draw the cursor here instead of where the terminal has it. nil = the terminal's.
    public var cursor: Position?
    /// The overlay was computed for the screen after the app has fed this many `.output`
    /// events into its terminal; until then keep drawing the previous overlay. While an
    /// overlay is not empty, a new one is published after every `.output` event (even if
    /// the cells did not change), so an app that wants to be exact can draw an overlay
    /// only while it has fed exactly `afterOutput` events.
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
        /// Keys the engine models (printable, backspace, arrows) that were typed.
        var predicted = 0
        /// Screens that confirmed a prediction (earned credit).
        var confirmed = 0
        var wrong = 0
        var barriers = 0
        /// Times a guessed anchor made confirmed keys tentative again.
        var demoted = 0
    }

    static let srttShowAbove = 60.0
    static let srttHideAtOrBelow = 40.0
    static let srttFlagAbove = 160.0
    static let srttUnflagAtOrBelow = 100.0
    static let glitchThreshold: UInt64 = 250
    static let glitchFlagThreshold: UInt64 = 5000
    static let glitchRepairCount = 10
    static let glitchRepairInterval: UInt64 = 150
    /// Keys kept while the server does not answer; beyond this, prediction stops until
    /// the echo ack catches up.
    static let maxTyped = 512
    /// Rows of one logical line we model.
    static let maxLineRows = 8

    var mode: PredictionDisplay = .adaptive {
        didSet { if mode == .never { typed = []; anchor = nil; chain = [] } }
    }
    private(set) var stats = Stats()

    enum Key: Equatable {
        case text(String)
        case backspace
        case left
        case right
        case barrier(Barrier)
    }

    /// What a shell leaves behind after a key we do not predict.
    enum Barrier: Equatable {
        /// Enter, Ctrl-C: a fresh, empty line.
        case lineReset
        /// Ctrl-U: the cursor at the start of the line.
        case lineKill
        /// Up, Down, End, Ctrl-E, Tab: the cursor at the end of the line (Tab: usually).
        case toEnd
        /// Moves the cursor or deletes, never adds text: Home, Ctrl-A/B/F, word moves,
        /// Delete, Ctrl-W/K/L.
        case keepsEnd
        case other
    }

    private struct Typed {
        var key: Key
        var frame: UInt64
        var epoch: UInt64
        var at: UInt64
    }

    struct LineCell {
        var text: String
        /// Part of a wide character (its first or second column).
        var wide: Bool
        /// Linear index in the anchor this character came from; nil = typed.
        var origin: Int?

        func same(_ other: LineCell) -> Bool { text == other.text && wide == other.wide }
        var isBlank: Bool { text == " " && !wide }
        static let blank = LineCell(text: " ", wide: false, origin: nil)
    }

    /// One logical line of the screen as a run of cells, row after row.
    struct Line {
        var cols: Int
        var rows: Int
        var top: Int
        var cells: [LineCell]
        /// Linear index; `cells.count` = just past the end (a pending wrap on the last row).
        var cursor: Int
        /// Blank rows directly below the line the line may grow into.
        var blankRowsBelow: Int
        /// Left and backspace never take the cursor before this index.
        var minCursor: Int
        /// Where the line's text is known to end, counting spaces we saw typed (a typed
        /// trailing space looks like an empty cell, but the shell counts it when it decides
        /// to take the next row).
        var knownEnd: Int = 0
        /// The row after the line may continue it (the terminal says it wrapped, but the
        /// line's last cell is blank, so we cannot tell): nothing may shift past the end.
        var openEnd = false
        /// `knownEnd` is an upper bound of where the line ends: no spaces typed before we saw
        /// the line can hide past it.
        var endKnown = false

        var rowCount: Int { cells.count / cols }
        func position(_ index: Int) -> (row: Int, col: Int) { (top + index / cols, index % cols) }
        var textLength: Int { (cells.lastIndex { !$0.isBlank } ?? -1) + 1 }
    }

    private var typed: [Typed] = []
    private var anchor: Line?
    /// chain[i]: the anchor's line after typed[0...i]; shorter than `typed` when replay
    /// stopped at a key it cannot model.
    private var chain: [Line] = []
    private var epoch: UInt64 = 1
    private var confirmedEpoch: UInt64 = 0
    /// The prompt as last seen on an empty line (text before the cursor).
    private var prompt: [String]?
    /// The latest model of the line, for what the screen cannot show (typed spaces).
    private var remembered: Line?
    /// What the keys the screen reflects told us about the line's end, while nothing has
    /// been typed since: it still holds when the next key comes, even if the screen kept
    /// changing meanwhile (a command's output, then its prompt).
    private var lastHint = EndHint.none
    /// The last barrier dropped, while nothing has been typed since (for the prompt).
    private var lastBarrier: (kind: Barrier, frame: UInt64)?
    private var overflowUntil: UInt64?
    private(set) var serverAck: UInt64 = 0
    private(set) var echoAck: UInt64 = 0

    private var srttTrigger = false
    private var flagging = false
    private var glitchTrigger = 0
    private var lastQuickConfirmation: UInt64 = 0

    // MARK: Inputs

    /// Keys typed by the user, travelling in user-stream state `frame`.
    func userInput(_ bytes: Data, frame: UInt64, truth: Terminal, now: UInt64) {
        guard mode != .never else { return }
        for key in Self.parse(bytes) {
            if let until = overflowUntil {
                overflowUntil = max(until, frame)
                continue
            }
            if typed.isEmpty {
                // Everything typed earlier is on this screen.
                anchor = capture(truth, extending: nil, hint: lastHint,
                                 learnPrompt: lastBarrier.map { echoAck >= $0.frame && [.lineReset, .lineKill].contains($0.kind) } ?? false,
                                 models: remembered.map { [$0] } ?? [])
                lastBarrier = nil
                lastHint = .none
            }
            typed.append(Typed(key: key, frame: frame, epoch: epoch, at: now))
            if case .barrier = key {
                stats.barriers += 1
                epoch += 1
            } else {
                stats.predicted += 1
            }
            if typed.count > Self.maxTyped {
                overflowUntil = frame
                typed = []
                anchor = nil
            }
        }
        rebuildChain()
    }

    /// A resize travels in user state `frame`: everything we predicted is moot.
    func resized(frame: UInt64) {
        guard mode != .never else { return }
        typed.append(Typed(key: .barrier(.other), frame: frame, epoch: epoch, at: 0))
        stats.barriers += 1
        epoch += 1
        anchor = nil
        chain = []
    }

    /// A new host state was applied to `truth`.
    func hostStateApplied(serverAck: UInt64, echoAck: UInt64?, truth: Terminal, now: UInt64) {
        self.serverAck = max(self.serverAck, serverAck)
        if let echoAck { self.echoAck = max(self.echoAck, echoAck) }
        if let until = overflowUntil {
            guard self.echoAck >= until else { return }
            overflowUntil = nil
        }
        guard mode != .never, !typed.isEmpty else {
            anchor = nil
            chain = []
            return
        }
        let reflected = typed.prefix { $0.frame <= self.echoAck }.count
        let received = typed.prefix { $0.frame <= self.serverAck }.count
        let exact = reflected == received
        var contradicted = false

        if let anchor {
            let modelled = chain.count
            if reflected <= min(received, modelled) {
                for j in reflected...min(received, modelled) {
                    let image = j == 0 ? anchor : chain[j - 1]
                    guard Self.matches(image, truth) else { continue }
                    if j > 0, Self.gainsCharacter(image, over: anchor) {
                        confirmed(epoch: typed[j - 1].epoch, age: now - min(now, typed[j - 1].at), now: now)
                    }
                    settle(dropping: j, truth: truth, extent: image, certain: true)
                    return
                }
            }
            // The screen is none of the states our keys lead to. If it may reflect a key
            // we could not model, there is no verdict; otherwise the prediction was wrong.
            if received <= modelled {
                wrong()
                contradicted = true
            }
        }
        // Anchor on this screen, taking every key the server had as reflected. When that
        // is a guess (keys between echo ack and ack_num), the keys after it become
        // tentative: nothing is drawn until a later screen matches an image built on the
        // guess, which proves it.
        if !exact && typed[received...].contains(where: { $0.epoch <= confirmedEpoch }) {
            stats.demoted += 1
            demote()
        }
        settle(dropping: received, truth: truth, extent: nil, certain: exact, contradicted: contradicted)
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
        for key in typed.prefix(chain.count) {
            let age = now >= key.at ? now - key.at : 0
            if age >= Self.glitchFlagThreshold {
                glitchTrigger = Self.glitchRepairCount * 2
            } else if age >= Self.glitchThreshold && glitchTrigger < Self.glitchRepairCount {
                glitchTrigger = Self.glitchRepairCount
            }
        }
    }

    /// When `tick` next has something to decide, if ever.
    func nextDeadline(now: UInt64) -> UInt64? {
        guard !chain.isEmpty, glitchTrigger < Self.glitchRepairCount * 2 else { return nil }
        var best: UInt64?
        for key in typed.prefix(chain.count) {
            for limit in [Self.glitchThreshold, Self.glitchFlagThreshold] {
                let at = key.at + limit
                if at > now, best.map({ at < $0 }) ?? true { best = at }
            }
        }
        return best
    }

    // MARK: Output

    var hasPending: Bool { !chain.isEmpty }

    private var showing: Bool {
        switch mode {
        case .never: return false
        case .always: return true
        case .adaptive: return srttTrigger || glitchTrigger > 0
        }
    }

    /// How many of the replayed keys may be drawn: those of confirmed epochs.
    private var displayable: Int {
        var d = 0
        while d < chain.count && typed[d].epoch <= confirmedEpoch { d += 1 }
        return d
    }

    func overlay(truth: Terminal, afterOutput: Int) -> PredictionOverlay {
        let none = PredictionOverlay(cells: [], cursor: nil, afterOutput: afterOutput)
        let shown = displayable
        // The anchor must be this very screen (it always is; this is the guarantee).
        guard showing, shown > 0, let anchor, Self.matches(anchor, truth) else { return none }
        let image = chain[shown - 1]
        let underline = flagging || glitchTrigger > Self.glitchRepairCount
        var cells: [PredictionOverlay.Cell] = []
        for (i, cell) in image.cells.enumerated() {
            let at = image.position(i)
            guard at.row < truth.rows, !cell.same(Self.cell(truth, at.col, at.row)) else { continue }
            let from = cell.origin.map { anchor.position($0) }.map { PredictionOverlay.Position(row: $0.row, col: $0.col) }
            cells.append(PredictionOverlay.Cell(row: at.row, col: at.col, text: cell.text, flagged: underline,
                                                styleFrom: from))
        }
        var cursor: PredictionOverlay.Position?
        if !Self.cursorMatches(image, truth) {
            let at = image.position(image.cursor)
            if at.row < truth.rows { cursor = PredictionOverlay.Position(row: at.row, col: at.col) }
        }
        return PredictionOverlay(cells: cells, cursor: cursor, afterOutput: afterOutput)
    }

    /// For tests: the user states of the keys whose prediction is drawable now.
    var debugDisplayedFrames: [UInt64] { typed.prefix(displayable).map(\.frame) }
    /// For tests: keys kept, keys replayed, whether there is an anchor.
    var debugState: (typed: Int, replayed: Int, anchored: Bool) { (typed.count, chain.count, anchor != nil) }
    /// For tests: the engine's state in words.
    var debugDump: String {
        var s = "echo \(echoAck) ack \(serverAck) epoch \(epoch) confirmed \(confirmedEpoch) drawable \(displayable)\n"
        s += "keys: " + typed.map { "\($0.key)@\($0.frame)e\($0.epoch)" }.joined(separator: " ") + "\n"
        if let anchor {
            s += "anchor top \(anchor.top) rows \(anchor.rowCount) cursor \(anchor.cursor) min \(anchor.minCursor) below \(anchor.blankRowsBelow) end \(anchor.endKnown ? "\(anchor.knownEnd)" : "?") open \(anchor.openEnd): "
            s += anchor.cells.map(\.text).joined().debugDescription + "\n"
        } else {
            s += "no anchor\n"
        }
        for (i, image) in chain.enumerated() {
            s += "  \(i): cursor \(image.cursor) " + image.cells.map(\.text).joined().debugDescription + "\n"
        }
        return s
    }

    /// For tests: how many of the kept keys an overlay would draw now, and the screen rows
    /// of that prediction's line.
    var debugDrawable: (count: Int, rows: ClosedRange<Int>?) {
        let d = displayable
        guard d > 0 else { return (0, nil) }
        let image = chain[d - 1]
        return (d, image.top...(image.top + image.rowCount - 1))
    }

    // MARK: Judging screens

    /// The first `count` kept keys are on `truth`, which becomes the anchor. `certain`:
    /// known exactly (not assumed), so a fresh prompt seen on it can be remembered.
    /// `contradicted`: the screen is none of the states our model led to.
    private func settle(dropping count: Int, truth: Terminal, extent: Line?, certain: Bool, contradicted: Bool = false) {
        let models = (anchor.map { [$0] } ?? []) + chain + (remembered.map { [$0] } ?? [])
        let dropped = typed.prefix(count)
        // What the keys the screen reflects tell us about where the line ends. On a guessed
        // screen this is a guess too, but everything predicted from it stays tentative
        // until a later screen matches (see above); only the prompt is not learnt from a
        // guess.
        var hint = EndHint.none
        var lastDroppedBarrier: (kind: Barrier, frame: UInt64)?
        if !contradicted {
            let b = dropped.lastIndex { if case .barrier = $0.key { return true } else { return false } }
            let since = b.map { dropped[(dropped.index(after: $0))...] } ?? dropped[...]
            let insertions = since.filter { if case .text = $0.key { return true } else { return false } }.count
            if let b, case .barrier(let kind) = dropped[b].key {
                lastDroppedBarrier = (kind, dropped[b].frame)
                switch kind {
                case .lineReset: hint = .fresh(spaces: since.filter { $0.key == .text(" ") }.count)
                case .toEnd: if since.isEmpty { hint = .cursorAtEnd }
                case .keepsEnd:
                    // The model just before the barrier, if replay got that far.
                    let index = b - dropped.startIndex
                    if chain.count == index, let before = index == 0 ? anchor : chain[index - 1] {
                        hint = .from(before, insertions: insertions)
                    }
                case .lineKill, .other: break
                }
            } else if let anchor {
                hint = .from(anchor, insertions: insertions)
            }
        }
        typed.removeFirst(count)
        let learnPrompt = certain && lastDroppedBarrier?.kind != nil && dropped.last.map { k in
            if case .barrier(let kind) = k.key { return kind == .lineReset || kind == .lineKill } else { return false }
        } == true
        let line = capture(truth, extending: extent, hint: hint, learnPrompt: learnPrompt, models: models)
        if let line { remembered = line }
        if typed.isEmpty {
            if case .from = hint { hint = line.map { .from($0, insertions: 0) } ?? .none }
            lastHint = hint
            lastBarrier = dropped.last.flatMap { k in
                if case .barrier(let kind) = k.key { return (kind, k.frame) } else { return nil }
            }
        } else {
            lastHint = .none
            lastBarrier = nil
        }
        anchor = typed.isEmpty ? nil : line
        rebuildChain()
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
        demote()
    }

    /// Every kept key must earn confidence again (keys after a barrier one epoch later).
    private func demote() {
        var next = epoch + 1
        for i in typed.indices {
            typed[i].epoch = next
            if case .barrier = typed[i].key { next += 1 }
        }
        epoch = next
    }

    private func rebuildChain() {
        chain = []
        guard var line = anchor else { return }
        for key in typed {
            guard let next = Self.apply(key.key, to: line) else { break }
            chain.append(next)
            line = next
        }
    }

    /// The screen gained a non-blank character we predicted.
    private static func gainsCharacter(_ image: Line, over anchor: Line) -> Bool {
        for (i, cell) in image.cells.enumerated() where !cell.isBlank {
            if i >= anchor.cells.count || !anchor.cells[i].same(cell) { return true }
        }
        return false
    }

    static func matches(_ line: Line, _ truth: Terminal) -> Bool {
        guard truth.cols == line.cols, truth.rows == line.rows else { return false }
        for (i, cell) in line.cells.enumerated() {
            let at = line.position(i)
            guard at.row < truth.rows, cell.same(Self.cell(truth, at.col, at.row)) else { return false }
        }
        return cursorMatches(line, truth)
    }

    /// The truth's cursor is where the line says, counting a pending wrap at the end of a
    /// row as the start of the next.
    static func cursorMatches(_ line: Line, _ truth: Terminal) -> Bool {
        let c = truth.getCursorLocation()
        let at = line.position(line.cursor)
        if c.x == at.col && c.y == at.row { return true }
        return c.x >= truth.cols && at.col == 0 && c.y + 1 == at.row
    }

    // MARK: The line model

    static func apply(_ key: Key, to line: Line) -> Line? {
        var l = line
        switch key {
        case .text(let ch):
            guard l.cursor <= l.cells.count, !l.openEnd, !l.cells[l.cursor...].contains(where: \.wide),
                  // Spaces we never saw typed could make the shell take a new row here, and
                  // there is none: it would scroll.
                  l.endKnown || l.blankRowsBelow > 0 else { return nil }
            l.knownEnd = max(l.knownEnd, l.textLength, l.cursor) + 1
            l.cells.insert(LineCell(text: ch, wide: false, origin: nil), at: l.cursor)
            if l.cells[l.cells.count - 1].isBlank {
                l.cells.removeLast()
            } else {
                // The line was full: it flows into a new row.
                guard l.blankRowsBelow > 0 else { return nil }
                l.blankRowsBelow -= 1
                l.cells += Array(repeating: .blank, count: l.cols - 1)
            }
            l.cursor += 1
        case .backspace:
            guard l.cursor > l.minCursor, l.cursor <= l.cells.count, !l.openEnd,
                  !l.cells[(l.cursor - 1)...].contains(where: \.wide) else { return nil }
            l.knownEnd = max(l.knownEnd, l.textLength, l.cursor) - 1
            l.cells.remove(at: l.cursor - 1)
            l.cells.append(.blank)
            l.cursor -= 1
        case .left:
            guard l.cursor > l.minCursor, l.cursor <= l.cells.count, !l.cells[l.cursor - 1].wide else { return nil }
            l.cursor -= 1
        case .right:
            guard l.cursor < l.cells.count, !l.cells[l.cursor].wide,
                  l.cells[l.cursor...].contains(where: { !$0.isBlank }) else { return nil }
            l.cursor += 1
        case .barrier:
            return nil
        }
        // A line (or cursor) that reaches the end of a row takes the next row too.
        let needed = max(l.cursor, l.textLength, l.knownEnd) / l.cols + 1
        if needed > l.rowCount {
            let more = needed - l.rowCount
            guard more <= l.blankRowsBelow else { return nil }
            l.blankRowsBelow -= more
            l.cells += Array(repeating: .blank, count: more * l.cols)
        }
        return l
    }

    /// What we know about where a line ends beyond what its screen shows (typed spaces
    /// are invisible), from the keys a screen reflects.
    enum EndHint {
        case none
        /// A fresh, empty line (Enter, Ctrl-C), then keys we model, `spaces` of them spaces.
        case fresh(spaces: Int)
        /// Nothing since a key that leaves the cursor at the end (Up, Down, End, Tab).
        case cursorAtEnd
        /// This model's bound still holds, plus `insertions` characters since.
        case from(Line, insertions: Int)
    }

    /// The cursor's logical line on `truth`, at least as far as `extent` reaches. `hint`:
    /// what the keys the screen reflects tell about the line's end; `learnPrompt`: the
    /// screen is known (not assumed) to show the line a line reset left.
    private func capture(_ truth: Terminal, extending extent: Line?, hint: EndHint, learnPrompt: Bool,
                         models: [Line]) -> Line? {
        let c = truth.getCursorLocation()
        let cols = truth.cols, rows = truth.rows
        guard c.y >= 0, c.y < rows, c.x >= 0, c.x <= cols, cols > 1 else { return nil }
        // A row continues the one above when the terminal says it wrapped there and that
        // row really ends in a character. (Wrapped flags can be stale: a repair of the
        // screen rewrites cells, not flags. A stale flag must only make the line shorter.)
        func continues(_ row: Int) -> Bool {
            row > 0 && truth.getLine(row: row)?.isWrapped == true && !Self.cell(truth, cols - 1, row - 1).isBlank
        }
        var top = c.y, bottom = c.y
        while top > 0, c.y - top < Self.maxLineRows - 1, continues(top) { top -= 1 }
        while bottom + 1 < rows, bottom - top < Self.maxLineRows - 1, continues(bottom + 1) { bottom += 1 }
        if let extent, extent.cols == cols, extent.rows == rows {
            top = min(top, extent.top)
            bottom = min(rows - 1, max(bottom, extent.top + extent.rowCount - 1))
        }
        var cells: [LineCell] = []
        cells.reserveCapacity((bottom - top + 1) * cols)
        for row in top...bottom {
            for col in 0..<cols {
                var cell = Self.cell(truth, col, row)
                cell.origin = cells.count
                cells.append(cell)
            }
        }
        var below = 0
        while bottom + 1 + below < rows, below < 2,
              (0..<cols).allSatisfy({ Self.cell(truth, $0, bottom + 1 + below).isBlank }) {
            below += 1
        }
        var line = Line(cols: cols, rows: rows, top: top, cells: cells, cursor: (c.y - top) * cols + c.x,
                        blankRowsBelow: below, minCursor: 0)
        line.knownEnd = max(line.textLength, line.cursor)
        let restBlank = line.cursor <= cells.count && cells[line.cursor...].allSatisfy(\.isBlank)
        // An upper bound of where the line ends (only too long is safe), from the keys:
        var bounds: [Int] = []
        switch hint {
        case .fresh(let spaces):
            // Only typed spaces can hide past the last character.
            bounds.append(max(line.textLength + spaces, line.cursor))
        case .cursorAtEnd:
            if line.cursor >= line.textLength { bounds.append(line.cursor) }
        case .from(let model, let insertions):
            // The same line: in the same place or moved up by a scroll, and still starting
            // with the prompt the model knew.
            let sameLine = model.top >= top && model.minCursor > 0 && model.minCursor <= cells.count
                && zip(model.cells.prefix(model.minCursor), cells).allSatisfy { $0.same($1) }
            if model.endKnown, model.cols == cols, model.rows == rows, sameLine {
                bounds.append(model.knownEnd + insertions)
            }
        case .none:
            break
        }
        if let extent, extent.endKnown, extent.cols == cols, extent.rows == rows, extent.top >= top {
            // The screen is this predicted image, which knew every space typed.
            bounds.append(extent.knownEnd + (extent.top - top) * cols)
        }
        if bounds.isEmpty {
            // Failing that, a model of this very line (same place, same text). Several may
            // match (a typed space changes no text); the longest is the safe side.
            for known in models where known.endKnown && known.cols == cols && known.rows == rows && known.top == top
                && known.cells.count <= cells.count && zip(known.cells, cells).allSatisfy({ $0.same($1) }) {
                bounds = [max(bounds.first ?? 0, known.knownEnd)]
            }
        }
        if let bound = bounds.min() {
            line.knownEnd = max(line.knownEnd, bound)
            line.endKnown = true
        }
        line.openEnd = bottom + 1 < rows && truth.getLine(row: bottom + 1)?.isWrapped == true
            && !(0..<cols).allSatisfy({ Self.cell(truth, $0, bottom + 1).isBlank })
        if learnPrompt, line.cursor > 0, restBlank {
            prompt = cells[..<line.cursor].map(\.text)
        }
        line.minCursor = promptEnd(line)
        return line
    }

    /// Where the editable text starts: the prompt as last seen on an empty line, or a
    /// usual prompt ending near the start, or the start of the row.
    private func promptEnd(_ line: Line) -> Int {
        if let prompt, !prompt.isEmpty, prompt.count <= line.cursor,
           zip(prompt, line.cells).allSatisfy({ $0 == $1.text }) {
            return prompt.count
        }
        let texts = line.cells.prefix(min(line.cursor, line.cols)).map(\.text)
        if texts.count >= 2 {
            for i in 0..<(texts.count - 1) where texts[i + 1] == " " && ["$", "#", "%", ">", "❯"].contains(texts[i]) {
                return i + 2
            }
        }
        return 0
    }

    // MARK: Helpers

    static func cell(_ t: Terminal, _ col: Int, _ row: Int) -> LineCell {
        guard let data = t.getCharData(col: col, row: row) else { return .blank }
        if data.width == 0 { return LineCell(text: "", wide: true, origin: nil) }
        var text = data.getText()
        if text.isEmpty || text == "\u{0}" { text = " " }
        return LineCell(text: text, wide: data.width > 1, origin: nil)
    }

    static func text(_ t: Terminal, _ col: Int, _ row: Int) -> String {
        guard let s = t.getText(col: col, row: row), !s.isEmpty, s != "\u{0}" else { return " " }
        return s
    }

    /// Characters other than ASCII that every terminal involved draws one column wide:
    /// letters, digits, punctuation and symbols of Latin-1, Latin Extended-A/B, IPA,
    /// Greek and Cyrillic (no combining marks), and the common typographic punctuation an
    /// iOS keyboard may produce (dashes, curly quotes, ellipsis).
    static func isNarrowText(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        let inRange = (0xA1...0x24F).contains(v) || (0x250...0x2AF).contains(v) || (0x370...0x3FF).contains(v)
            || (0x400...0x4FF).contains(v) || [0x2013, 0x2014, 0x2018, 0x2019, 0x201A, 0x201C, 0x201D, 0x201E, 0x2026].contains(v)
        guard inRange, v != 0xAD else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    static func parse(_ bytes: Data) -> [Key] { parseRanges(bytes).map(\.key) }

    /// Splits one chunk of user input into keys, with the bytes each came from. A sequence
    /// cut off at the end of the chunk counts as a barrier (SwiftTerm sends each key's
    /// bytes in one chunk).
    static func parseRanges(_ bytes: Data) -> [(key: Key, bytes: Range<Int>)] {
        var keys: [(key: Key, bytes: Range<Int>)] = []
        let b = [UInt8](bytes)
        var i = 0
        while i < b.count {
            let start = i
            defer { keys[keys.count - 1].bytes = start..<min(i, b.count) }
            let byte = b[i]
            switch byte {
            case 0x20...0x7e:
                keys.append((.text(String(Character(UnicodeScalar(byte)))), 0..<0))
                i += 1
            case 0x7f:
                keys.append((.backspace, 0..<0))
                i += 1
            case 0x0d, 0x03:
                keys.append((.barrier(.lineReset), 0..<0))
                i += 1
            case 0x15:
                keys.append((.barrier(.lineKill), 0..<0))
                i += 1
            case 0x05, 0x09:
                keys.append((.barrier(.toEnd), 0..<0))
                i += 1
            case 0x01, 0x02, 0x06, 0x0b, 0x0c, 0x17:
                keys.append((.barrier(.keepsEnd), 0..<0))
                i += 1
            case 0x1b:
                if i + 2 < b.count, b[i + 1] == UInt8(ascii: "[") || b[i + 1] == UInt8(ascii: "O") {
                    if b[i + 2] == UInt8(ascii: "C") { keys.append((.right, 0..<0)); i += 3; continue }
                    if b[i + 2] == UInt8(ascii: "D") { keys.append((.left, 0..<0)); i += 3; continue }
                    if [UInt8(ascii: "A"), UInt8(ascii: "B"), UInt8(ascii: "F")].contains(b[i + 2]) {
                        keys.append((.barrier(.toEnd), 0..<0)); i += 3; continue
                    }
                    if i + 3 < b.count, b[i + 1] == UInt8(ascii: "["), b[i + 2] == UInt8(ascii: "4"), b[i + 3] == UInt8(ascii: "~") {
                        keys.append((.barrier(.toEnd), 0..<0)); i += 4; continue
                    }
                    if b[i + 2] == UInt8(ascii: "H") { keys.append((.barrier(.keepsEnd), 0..<0)); i += 3; continue }
                    if i + 3 < b.count, b[i + 1] == UInt8(ascii: "["), [UInt8(ascii: "1"), UInt8(ascii: "3")].contains(b[i + 2]),
                       b[i + 3] == UInt8(ascii: "~") {
                        keys.append((.barrier(.keepsEnd), 0..<0)); i += 4; continue
                    }
                    if i + 5 < b.count, b[i + 1] == UInt8(ascii: "["), b[i + 2] == UInt8(ascii: "1"), b[i + 3] == UInt8(ascii: ";"),
                       [UInt8(ascii: "C"), UInt8(ascii: "D")].contains(b[i + 5]) {
                        keys.append((.barrier(.keepsEnd), 0..<0)); i += 6; continue
                    }
                }
                if i + 1 < b.count, [UInt8(ascii: "b"), UInt8(ascii: "f")].contains(b[i + 1]) {
                    keys.append((.barrier(.keepsEnd), 0..<0)); i += 2; continue
                }
                keys.append((.barrier(.other), 0..<0))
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
            case 0xc2...0xf4:
                let length = byte >= 0xf0 ? 4 : byte >= 0xe0 ? 3 : 2
                if i + length <= b.count, b[(i + 1)..<(i + length)].allSatisfy({ (0x80...0xbf).contains($0) }),
                   let s = String(bytes: b[i..<(i + length)], encoding: .utf8), s.unicodeScalars.count == 1,
                   let scalar = s.unicodeScalars.first, isNarrowText(scalar) {
                    keys.append((.text(s), 0..<0))
                } else {
                    keys.append((.barrier(.other), 0..<0))
                }
                i += 1
                while i < b.count, (0x80...0xbf).contains(b[i]) { i += 1 }
            default:
                keys.append((.barrier(.other), 0..<0))
                i += 1
            }
        }
        return keys
    }
}
