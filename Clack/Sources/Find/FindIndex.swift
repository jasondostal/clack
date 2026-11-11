import Foundation
import SwiftTerm

/// Where the find index copies rows from: the terminal view (`terminalContentSnapshot`
/// is safe from any thread), or a stand-in in tests.
protocol FindSnapshotSource: AnyObject {
    func snapshot(_ region: TerminalContentRegion) -> TerminalContentSnapshot?
}

/// The terminal's text as search lines, kept up to date by copying only what can have
/// changed since the last update.
///
/// SwiftTerm facts relied on (TerminalContentSnapshot.swift, Terminal.swift, Buffer.swift):
/// - `absoluteRow` is the buffer index plus `linesTop`, the number of rows trimmed off
///   the top since the buffer was made, so a row keeps its number while output scrolls
///   and the scrollback trims.
/// - A row above the live screen (the last `rows` rows) doesn't change after it scrolls
///   up, except through a resize that reflows (the column count changes), a reset or a
///   cleared scrollback. The last two set `linesTop` back to 0, so numbers start over.
/// - `.rows(0..<0)` copies no rows but reports `linesTop` (as `capturedRange`),
///   `liveTopRow`, the size and which buffer is shown, under the terminal lock.
///
/// So each update re-copies only the rows from the live screen as it last was (or as it
/// is now, if that is higher up) to the end, drops rows trimmed off the top, and starts
/// over when the columns or the buffer change, or when numbers went backwards. A cheap
/// check of two kept rows against the terminal catches numbers that started over and
/// caught up between updates.
final class FindIndex {
    private(set) var rows: [FindRowText] = []
    private(set) var lines: [FindLine] = []
    private(set) var cols = 0
    private(set) var bufferKind: Terminal.BufferKind = .normal
    /// The live screen's top at the last update.
    private var liveTop: Int?
    /// Rows copied by the last update (for tests and the timing log).
    private(set) var lastCopied = 0
    /// The last update changed the text (rows came, went or changed): false when it
    /// copied the same rows again (a frame that redrew without new output).
    private(set) var lastChanged = true

    /// Rows per copy: each copy holds the terminal lock, so it is kept short.
    let chunk: Int

    init(chunk: Int = 256) {
        self.chunk = max(1, chunk)
    }

    var firstRow: Int? { rows.first?.row }

    func reset() {
        rows = []
        lines = []
        liveTop = nil
    }

    /// Brings the index up to date with the terminal. False when there is no terminal.
    @discardableResult
    func update(from source: FindSnapshotSource) -> Bool {
        lastCopied = 0
        lastChanged = true
        guard let head = source.snapshot(.rows(0..<0)) else {
            reset()
            return false
        }
        let before = (first: rows.first?.row, count: rows.count)
        let top = head.capturedRange.lowerBound
        let currentLiveTop = head.liveTopRow
        if head.dimensions.cols != cols || head.bufferKind != bufferKind || (firstRow.map { top < $0 } ?? false) {
            reset()
            cols = head.dimensions.cols
            bufferKind = head.bufferKind
        }
        dropRows(before: top)

        var from = min(liveTop ?? top, currentLiveTop)
        from = min(from, (rows.last?.row ?? (top - 1)) + 1)
        from = max(from, top)
        if !keptRowsStillMatch(source: source, before: from) {
            reset()
            cols = head.dimensions.cols
            bufferKind = head.bufferKind
            from = top
        }
        let previous = rows.drop { $0.row < from }
        let keptBefore = rows.count - previous.count
        dropRows(from: from)

        var next = from
        var fresh: [FindRowText] = []
        while true {
            guard let part = source.snapshot(.rows(next..<(next + chunk))) else { break }
            for row in part.rows where row.absoluteRow >= (fresh.last?.row ?? rows.last?.row ?? Int.min) + 1 {
                fresh.append(FindRowText(row))
            }
            if part.rows.count < chunk { break }
            next = part.capturedRange.upperBound
        }
        lastCopied = fresh.count
        lastChanged = before.first != rows.first?.row || keptBefore + previous.count != before.count
            || previous.count != fresh.count || !zip(previous, fresh).allSatisfy { $0.row == $1.row && $0.sameText(as: $1) }
        appendRows(fresh)
        liveTop = currentLiveTop
        return true
    }

    /// The oldest kept row and the newest one kept as it is still say the same thing in
    /// the terminal (else numbering started over: a reset or a cleared scrollback).
    private func keptRowsStillMatch(source: FindSnapshotSource, before end: Int) -> Bool {
        guard let first = rows.first, first.row < end else { return true }
        var probes = [first]
        if let lastKept = rows.last(where: { $0.row < end }), lastKept.row != first.row { probes.append(lastKept) }
        for probe in probes {
            guard let copy = source.snapshot(.rows(probe.row..<(probe.row + 1)))?.rows.first,
                  copy.absoluteRow == probe.row,
                  FindRowText(copy).sameText(as: probe) else { return false }
        }
        return true
    }

    private func dropRows(before top: Int) {
        guard let first = rows.first, first.row < top else { return }
        let count = rows.firstIndex { $0.row >= top } ?? rows.count
        rows.removeFirst(count)
        // A line that started above the top is rebuilt from what is left of it.
        let lineCount = lines.firstIndex { $0.firstRow >= top } ?? lines.count
        lines.removeFirst(lineCount)
        let end = lines.first?.firstRow ?? Int.max
        lines.insert(contentsOf: FindLine.lines(of: rows.prefix { $0.row < end }), at: 0)
    }

    private func dropRows(from start: Int) {
        if let index = rows.firstIndex(where: { $0.row >= start }) {
            rows.removeSubrange(index...)
        }
        // The line just above may continue into a re-copied row: rebuild it too.
        while let last = lines.last, last.lastRow >= start - 1 {
            lines.removeLast()
        }
    }

    private func appendRows(_ fresh: [FindRowText]) {
        rows.append(contentsOf: fresh)
        let covered = lines.last?.lastRow ?? Int.min
        let start = rows.firstIndex { $0.row > covered } ?? rows.count
        lines.append(contentsOf: FindLine.lines(of: rows[start...]))
    }
}
