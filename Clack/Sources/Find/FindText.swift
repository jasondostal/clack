import Foundation
import SwiftTerm

// Find in the terminal: the text model. Rows copied out of SwiftTerm (the public,
// thread-safe `terminalContentSnapshot`, by scroll-invariant row number) become search
// text with a map back to cells; soft-wrapped rows join into one logical line, so a
// match can run across a wrap. Nothing here touches a view: it is all plain values,
// built and searched off the main thread (FindWorker) and tested on its own.
//
// Why not SwiftTerm's own search (TerminalView.findNext/findPrevious/searchMatchSummary)?
// It shows only the current match (as the selection, which is the user's), counts by
// searching everything again on the main thread under the terminal lock on every call,
// and its line cache is keyed by buffer index with a 15 s lifetime, so with output
// arriving (rows shifting once the scrollback is full, the live screen changing) it can
// report text that is no longer there. Rows by scroll-invariant number don't move.

/// What the find bar looks for.
struct FindQuery: Equatable {
    var text = ""
    var caseSensitive = false
    var regex = false

    var isEmpty: Bool { text.isEmpty }
}

/// A place in the terminal: a scroll-invariant row (SwiftTerm's `absoluteRow`) and a column.
struct FindPosition: Hashable, Comparable {
    var row: Int
    var col: Int

    static func < (a: FindPosition, b: FindPosition) -> Bool {
        a.row != b.row ? a.row < b.row : a.col < b.col
    }
}

/// The cells a match covers on one row.
struct FindSegment: Equatable {
    var row: Int
    var columns: Range<Int>
}

/// One match: a segment per row it covers (more than one when it runs across a wrap).
struct FindMatch: Equatable {
    var segments: [FindSegment]

    var start: FindPosition { FindPosition(row: segments[0].row, col: segments[0].columns.lowerBound) }
    var rows: ClosedRange<Int> { segments[0].row...segments[segments.count - 1].row }
}

/// One terminal row as search text: its UTF-16 units and, for each unit, the column of
/// the cell it came from and that cell's width (2 for a wide character).
struct FindRowText: Equatable {
    let row: Int
    /// This row continues the one above (a soft wrap).
    let isWrapped: Bool
    let units: [UInt16]
    let columns: [Int16]
    let widths: [UInt8]
    /// Units up to the last cell anything was written to: what a row that wraps on into
    /// the next contributes (the cells after it are a gap the wrap left, e.g. a wide
    /// character that didn't fit).
    let writtenCount: Int
    /// Units up to the last cell that isn't blank: what the last row of a line contributes.
    let textCount: Int

    init(row: Int, isWrapped: Bool, cells: [TerminalCellSnapshot]) {
        self.row = row
        self.isWrapped = isWrapped
        var units: [UInt16] = [], columns: [Int16] = [], widths: [UInt8] = []
        units.reserveCapacity(cells.count)
        columns.reserveCapacity(cells.count)
        widths.reserveCapacity(cells.count)
        var written = 0, text = 0
        for (column, cell) in cells.enumerated() {
            // The second half of a wide character: its first half stands for both.
            guard cell.width > 0 else { continue }
            let unwritten = cell.text.isEmpty || cell.text == "\u{0}"
            let piece = unwritten ? [0x20] : Array(cell.text.utf16)
            let width = UInt8(clamping: max(1, cell.width))
            for unit in piece {
                units.append(unit)
                columns.append(Int16(clamping: column))
                widths.append(width)
            }
            if !unwritten {
                written = units.count
                if cell.text != " " { text = units.count }
            }
        }
        self.units = units
        self.columns = columns
        self.widths = widths
        writtenCount = written
        textCount = text
    }

    init(_ snapshot: TerminalContentRowSnapshot) {
        self.init(row: snapshot.absoluteRow, isWrapped: snapshot.isWrapped, cells: snapshot.cells)
    }

    /// Same text and wrap (for checking a cached row against the terminal).
    func sameText(as other: FindRowText) -> Bool {
        isWrapped == other.isWrapped && units == other.units
    }
}

/// Rows joined across soft wraps: one line as the program printed it.
struct FindLine {
    let rows: [FindRowText]
    /// How many units each row gives the line.
    let counts: [Int]
    let text: NSString

    init(rows: [FindRowText]) {
        self.rows = rows
        var counts: [Int] = []
        var units: [UInt16] = []
        for (index, row) in rows.enumerated() {
            let last = index == rows.count - 1
            let count = last ? row.textCount : row.writtenCount
            counts.append(count)
            units.append(contentsOf: row.units[0..<count])
        }
        self.counts = counts
        text = units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return "" }
            return NSString(characters: base, length: buffer.count)
        }
    }

    var firstRow: Int { rows[0].row }
    var lastRow: Int { rows[rows.count - 1].row }

    /// The cells a range of `text` covers, a segment per row.
    func segments(for range: NSRange) -> [FindSegment] {
        var segments: [FindSegment] = []
        var offset = 0
        let end = range.location + range.length
        for (index, row) in rows.enumerated() {
            let count = counts[index]
            let lower = max(range.location, offset), upper = min(end, offset + count)
            if lower < upper {
                let first = lower - offset, last = upper - offset - 1
                let startColumn = Int(row.columns[first])
                let endColumn = Int(row.columns[last]) + Int(row.widths[last])
                segments.append(FindSegment(row: row.row, columns: startColumn..<max(endColumn, startColumn + 1)))
            }
            offset += count
            if offset >= end { break }
        }
        return segments
    }

    /// Groups consecutive rows into lines: a row that isn't a wrap starts one, and so
    /// does the first row (its line may have started in a row no longer kept).
    static func lines<C: Collection>(of rows: C) -> [FindLine] where C.Element == FindRowText {
        var lines: [FindLine] = []
        var current: [FindRowText] = []
        for row in rows {
            if !row.isWrapped, !current.isEmpty {
                lines.append(FindLine(rows: current))
                current = []
            }
            current.append(row)
        }
        if !current.isEmpty { lines.append(FindLine(rows: current)) }
        return lines
    }
}

/// Searching lines.
enum FindMatcher {
    enum Failure: Error, Equatable {
        /// The regular expression doesn't compile.
        case invalidPattern
        /// It took longer than allowed (a pattern that backtracks without end).
        case tooSlow
    }

    struct Result: Equatable {
        var matches: [FindMatch]
        /// Stopped at the limit: there are more.
        var truncated: Bool
    }

    static let limit = 10_000

    /// Every match, top to bottom, none overlapping (each search continues after the
    /// last match). Empty matches (a regex like `x*`) are skipped. `shouldStop` is asked
    /// between lines (and inside a long regex scan): true abandons the search.
    static func search(_ lines: [FindLine], for query: FindQuery, limit: Int = limit,
                       timeLimit: TimeInterval = 2,
                       shouldStop: () -> Bool = { false }) throws -> Result {
        guard !query.isEmpty else { return Result(matches: [], truncated: false) }
        var matches: [FindMatch] = []
        let started = ProcessInfo.processInfo.systemUptime
        func outOfTime() -> Bool { ProcessInfo.processInfo.systemUptime - started > timeLimit }

        if query.regex {
            let options: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
            guard let regex = try? NSRegularExpression(pattern: query.text, options: options) else {
                throw Failure.invalidPattern
            }
            var tooSlow = false
            for line in lines {
                if shouldStop() { break }
                let length = line.text.length
                guard length > 0 else { continue }
                var full = false
                regex.enumerateMatches(in: line.text as String, options: [.reportProgress],
                                       range: NSRange(location: 0, length: length)) { result, _, stop in
                    if let result, result.range.length > 0 {
                        matches.append(FindMatch(segments: line.segments(for: result.range)))
                        if matches.count >= limit { full = true; stop.pointee = true; return }
                    }
                    if outOfTime() { tooSlow = true; stop.pointee = true }
                }
                if tooSlow { throw Failure.tooSlow }
                if full { return Result(matches: matches, truncated: true) }
            }
            return Result(matches: matches, truncated: false)
        }

        let needle = query.text as NSString
        let options: NSString.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
        for (index, line) in lines.enumerated() {
            if index % 256 == 0, shouldStop() { break }
            let length = line.text.length
            guard length >= 1 else { continue }
            var from = 0
            while from < length {
                let found = line.text.range(of: needle as String, options: options,
                                            range: NSRange(location: from, length: length - from))
                guard found.location != NSNotFound, found.length > 0 else { break }
                matches.append(FindMatch(segments: line.segments(for: found)))
                if matches.count >= limit { return Result(matches: matches, truncated: true) }
                from = found.location + found.length
            }
        }
        return Result(matches: matches, truncated: false)
    }
}
