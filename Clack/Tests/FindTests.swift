import SwiftTerm
import XCTest
@testable import Clack

// Find in the scrollback: the text model (rows to lines, cells to columns), the matcher,
// the incremental index as output arrives and the scrollback trims, and the controller
// (picking and keeping the current match, never scrolling on new output, the keyboard
// while the bar is open, one find per session). The terminal is a stand-in that answers
// `terminalContentSnapshot` the way SwiftTerm does; nothing touches a view.

/// A terminal buffer as SwiftTerm's snapshot sees it: rows numbered from `linesTop`,
/// the live screen the last `rows` of them.
final class FakeFindTerminal: FindSnapshotSource {
    var cols: Int
    var rows: Int
    var linesTop = 0
    var kind: Terminal.BufferKind = .normal
    private(set) var lines: [(cells: [TerminalCellSnapshot], wrapped: Bool)] = []
    private(set) var copiedRows = 0
    var maxLines = Int.max

    init(cols: Int = 20, rows: Int = 4) {
        self.cols = cols
        self.rows = rows
        for _ in 0..<rows { lines.append((Self.blankRow(cols), false)) }
    }

    static func blankRow(_ cols: Int) -> [TerminalCellSnapshot] {
        Array(repeating: TerminalCellSnapshot(text: "", width: 1, attribute: .empty), count: cols)
    }

    static func width(_ c: Character) -> Int {
        guard let scalar = c.unicodeScalars.first?.value else { return 1 }
        return (0x1100...0x115F).contains(scalar) || (0x2E80...0xA4CF).contains(scalar)
            || (0xAC00...0xD7A3).contains(scalar) || (0xFF00...0xFF60).contains(scalar) || scalar >= 0x1F300 ? 2 : 1
    }

    /// The rows `text` takes when printed (wrapping at the edge; a wide character that
    /// doesn't fit leaves the last cell unwritten).
    func layout(_ text: String) -> [(cells: [TerminalCellSnapshot], wrapped: Bool)] {
        var result: [(cells: [TerminalCellSnapshot], wrapped: Bool)] = []
        var row: [TerminalCellSnapshot] = []
        func flush() {
            while row.count < cols { row.append(TerminalCellSnapshot(text: "", width: 1, attribute: .empty)) }
            result.append((row, !result.isEmpty))
            row = []
        }
        for c in text {
            let w = Self.width(c)
            if row.count + w > cols { flush() }
            row.append(TerminalCellSnapshot(text: String(c), width: w, attribute: .empty))
            if w == 2 { row.append(TerminalCellSnapshot(text: "", width: 0, attribute: .empty)) }
        }
        flush()
        return result
    }

    /// Prints lines at the bottom (scrolling the screen up), trimming past `maxLines`.
    func print(_ texts: String...) {
        for text in texts { lines.append(contentsOf: layout(text)) }
        if lines.count > maxLines {
            let extra = lines.count - maxLines
            lines.removeFirst(extra)
            linesTop += extra
        }
    }

    /// Rewrites the line at a live-screen row (0 = top of the screen).
    func setLive(_ row: Int, _ text: String) {
        lines[lines.count - rows + row] = layout(text)[0]
    }

    /// ESC [ 3 J: the scrollback goes and numbering starts over.
    func clearScrollback() {
        lines.removeFirst(max(0, lines.count - rows))
        linesTop = 0
    }

    var liveTopRow: Int { linesTop + lines.count - min(rows, lines.count) }

    func snapshot(_ region: TerminalContentRegion) -> TerminalContentSnapshot? {
        let count = lines.count
        let liveStart = count - min(rows, count)
        let start: Int, end: Int
        switch region {
        case .all: start = 0; end = count
        case .viewport: start = liveStart; end = count
        case .history(let n): start = liveStart - min(max(0, n), liveStart); end = count
        case .rows(let range):
            start = min(max(range.lowerBound, linesTop) - linesTop, count)
            end = max(start, min(max(range.upperBound, linesTop) - linesTop, count))
        }
        copiedRows += end - start
        let copied = (start..<end).map { TerminalContentRowSnapshot(absoluteRow: linesTop + $0, cells: lines[$0].cells,
                                                                    isWrapped: lines[$0].wrapped) }
        let input = TerminalInputStateSnapshot(dimensions: TerminalDimensions(cols: cols, rows: rows),
                                               isAlternateBuffer: kind == .alt, applicationCursor: false,
                                               applicationKeypad: false, bracketedPasteMode: false, mouseMode: .off,
                                               keyboardEnhancementFlags: [], focusReportingEnabled: false)
        return TerminalContentSnapshot(inputState: input, bufferKind: kind, capturedRange: (linesTop + start)..<(linesTop + end),
                                       liveTopRow: linesTop + liveStart, rows: copied)
    }
}

private func row(_ text: String, cols: Int = 20, row: Int = 0) -> FindRowText {
    let fake = FakeFindTerminal(cols: cols, rows: 1)
    let laid = fake.layout(text)[0]
    return FindRowText(row: row, isWrapped: false, cells: laid.cells)
}

private func lines(_ terminal: FakeFindTerminal) -> [FindLine] {
    FindLine.lines(of: terminal.snapshot(.all)!.rows.map(FindRowText.init))
}

private func search(_ terminal: FakeFindTerminal, _ text: String, caseSensitive: Bool = false,
                    regex: Bool = false) throws -> [FindMatch] {
    try FindMatcher.search(lines(terminal), for: FindQuery(text: text, caseSensitive: caseSensitive, regex: regex)).matches
}

final class FindMatcherTests: XCTestCase {
    func testCaseInsensitiveByDefaultWithSeveralMatchesPerLine() throws {
        let t = FakeFindTerminal(cols: 40)
        t.print("Error: error again, ERROR")
        let found = try search(t, "error")
        XCTAssertEqual(found.map { $0.segments[0].columns }, [0..<5, 7..<12, 20..<25])
        XCTAssertEqual(try search(t, "error", caseSensitive: true).map(\.start.col), [7])
    }

    func testMatchAcrossASoftWrapHasASegmentPerRow() throws {
        let t = FakeFindTerminal(cols: 10)
        t.print("0123456connection")
        let found = try search(t, "connection")
        XCTAssertEqual(found.count, 1)
        let top = t.linesTop + t.snapshot(.all)!.rows.count - 2
        XCTAssertEqual(found[0].segments, [FindSegment(row: top, columns: 7..<10), FindSegment(row: top + 1, columns: 0..<7)])
    }

    func testHardLineBreaksDoNotJoin() throws {
        let t = FakeFindTerminal(cols: 10)
        t.print("abc con", "nection")
        XCTAssertTrue(try search(t, "connection").isEmpty)
    }

    func testWideCharactersMapToTheirTwoColumns() throws {
        let t = FakeFindTerminal(cols: 20)
        t.print("ab日本語cd")
        let found = try search(t, "本語c")
        XCTAssertEqual(found.first?.segments.first?.columns, 4..<9, "本 at 4-5, 語 at 6-7, c at 8")
        XCTAssertEqual(try search(t, "cd").first?.start.col, 8)
    }

    func testEmojiCells() throws {
        let t = FakeFindTerminal(cols: 20)
        t.print("ok 🦆 duck")
        XCTAssertEqual(try search(t, "🦆").first?.segments.first?.columns, 3..<5)
        XCTAssertEqual(try search(t, "duck").first?.start.col, 6)
    }

    func testWideCharacterThatWrappedLeavesNoGap() throws {
        let t = FakeFindTerminal(cols: 5)
        t.print("abcd日本")  // 日 doesn't fit in the last column: the cell stays unwritten
        XCTAssertEqual(try search(t, "d日").count, 1)
    }

    func testRegexWithCaseOptionAndBadPattern() throws {
        let t = FakeFindTerminal(cols: 40)
        t.print("retry_1 retry_22 Retry_3")
        XCTAssertEqual(try search(t, #"retry_\d+"#, regex: true).count, 3)
        XCTAssertEqual(try search(t, #"retry_\d+"#, caseSensitive: true, regex: true).count, 2)
        XCTAssertEqual(try search(t, #"\d{2}"#, regex: true).map(\.start.col), [14])
        XCTAssertThrowsError(try search(t, "retry_(", regex: true)) { error in
            XCTAssertEqual(error as? FindMatcher.Failure, .invalidPattern)
        }
    }

    func testEmptyRegexMatchesAreSkipped() throws {
        let t = FakeFindTerminal(cols: 20)
        t.print("aaa b")
        XCTAssertEqual(try search(t, "a*", regex: true).count, 1)
    }

    func testStopsAtTheLimit() throws {
        let t = FakeFindTerminal(cols: 40)
        for _ in 0..<30 { t.print("x x x x") }
        let result = try FindMatcher.search(lines(t), for: FindQuery(text: "x"), limit: 50)
        XCTAssertEqual(result.matches.count, 50)
        XCTAssertTrue(result.truncated)
    }

    func testTrailingBlanksAreTrimmedButInnerSpacesKept() {
        let r = row("a  b   ")
        XCTAssertEqual(r.textCount, 4)
        let line = FindLine(rows: [r])
        XCTAssertEqual(line.text, "a  b")
    }

    func testEmptyQueryFindsNothing() throws {
        let t = FakeFindTerminal()
        t.print("anything")
        XCTAssertTrue(try search(t, "").isEmpty)
    }

    /// 10,000 lines of build output (wrapping at 60 columns), searched as the worker does.
    func testSearchingTenThousandLinesIsQuick() throws {
        let t = FakeFindTerminal(cols: 60, rows: 40)
        for n in 1...10_000 { t.print(n % 7 == 0 ? "\(n) warning: unused variable 'retry_\(n % 13)' in module-\(n).c" : "\(n) compiled module-\(n).o") }
        let index = FindIndex()
        let copyStart = Date()
        index.update(from: t)
        let copy = Date().timeIntervalSince(copyStart)
        let start = Date()
        let result = try FindMatcher.search(index.lines, for: FindQuery(text: "warning"))
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.matches.count, 10_000 / 7)
        print("Find timing (test, simulator): index of \(index.rows.count) rows built in \(Int(copy * 1000)) ms; searched in \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 0.5)
    }
}

final class FindIndexTests: XCTestCase {
    private func texts(_ index: FindIndex) -> [String] { index.lines.map { $0.text as String } }

    func testCopiesOnlyTheLiveScreenAndNewRowsOnLaterUpdates() {
        let t = FakeFindTerminal(cols: 20, rows: 4)
        for n in 0..<100 { t.print("line \(n)") }
        let index = FindIndex(chunk: 16)
        index.update(from: t)
        XCTAssertEqual(index.lastCopied, 104)
        t.print("line 100", "line 101")
        index.update(from: t)
        XCTAssertEqual(index.lastCopied, 6, "the 4 rows that were live, and the 2 new ones")
        XCTAssertEqual(texts(index).suffix(2), ["line 100", "line 101"])
        XCTAssertEqual(texts(index).filter { $0.hasPrefix("line") }.count, 102)
    }

    func testTheLiveScreenChangingIsSeen() {
        let t = FakeFindTerminal(cols: 20, rows: 4)
        t.print("one", "two", "three", "four")
        let index = FindIndex()
        index.update(from: t)
        t.setLive(3, "FOUR!")
        index.update(from: t)
        XCTAssertEqual(texts(index).last, "FOUR!")
    }

    func testTrimmedRowsDropOff() throws {
        let t = FakeFindTerminal(cols: 20, rows: 4)
        t.maxLines = 50
        for n in 0..<50 { t.print("row \(n)") }
        let index = FindIndex()
        index.update(from: t)
        for n in 50..<80 { t.print("row \(n)") }
        index.update(from: t)
        XCTAssertEqual(index.firstRow, t.linesTop)
        XCTAssertFalse(texts(index).contains("row 0"))
        XCTAssertTrue(texts(index).contains("row 79"))
        XCTAssertEqual(index.rows.count, 50)
        XCTAssertEqual(Set(index.rows.map(\.row)).count, 50, "no row twice")
    }

    func testAWrappedLineCutByTheTrimIsRebuiltFromWhatIsLeft() {
        let t = FakeFindTerminal(cols: 10, rows: 2)
        t.maxLines = 6
        t.print("aaaaaaaaaabbbbbbbbbbcccc")  // three rows
        let index = FindIndex()
        index.update(from: t)
        t.print("x", "y", "z", "w")  // the first row of the long line goes
        index.update(from: t)
        XCTAssertEqual(texts(index).first, "bbbbbbbbbbcccc")
    }

    func testClearedScrollbackStartsOver() {
        let t = FakeFindTerminal(cols: 20, rows: 3)
        for n in 0..<20 { t.print("old \(n)") }
        let index = FindIndex()
        index.update(from: t)
        t.clearScrollback()
        for n in 0..<20 { t.print("new \(n)") }
        index.update(from: t)
        // The screen at the time of the clear stays (old 17-19); the scrollback above it went.
        XCTAssertEqual(texts(index).filter { $0.hasPrefix("old") }, ["old 17", "old 18", "old 19"],
                       "numbers started over and caught up: caught")
        XCTAssertEqual(texts(index).filter { $0.hasPrefix("new") }.count, 20)
    }

    func testAColumnChangeStartsOver() {
        let t = FakeFindTerminal(cols: 20, rows: 3)
        t.print("hello world")
        let index = FindIndex()
        index.update(from: t)
        t.cols = 30
        index.update(from: t)
        XCTAssertEqual(index.cols, 30)
        XCTAssertEqual(index.lastCopied, t.snapshot(.all)!.rows.count)
    }

    func testChunkSizeDoesNotChangeTheText() {
        let t = FakeFindTerminal(cols: 12, rows: 5)
        for n in 0..<77 { t.print("item \(n) of the list") }
        let small = FindIndex(chunk: 3), large = FindIndex(chunk: 1000)
        small.update(from: t)
        large.update(from: t)
        XCTAssertEqual(texts(small), texts(large))
    }
}

// MARK: - Controller

@MainActor
final class ManualFindScheduler: FindScheduler {
    final class Item: FindScheduledWork {
        let work: @MainActor () -> Void
        var cancelled = false
        init(_ work: @escaping @MainActor () -> Void) { self.work = work }
        func cancel() { cancelled = true }
    }

    private(set) var items: [Item] = []

    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> FindScheduledWork {
        let item = Item(work)
        items.append(item)
        return item
    }

    func runAll() {
        while let item = items.first {
            items.removeFirst()
            if !item.cancelled { item.work() }
        }
    }
}

@MainActor
final class FakeFindViewport: FindViewport {
    var visible: ClosedRange<Int>?
    private(set) var reveals: [FindMatch] = []
    private(set) var shown: (count: Int, current: Int?)?
    private(set) var cleared = 0

    func visibleRows() -> ClosedRange<Int>? { visible }
    func reveal(_ match: FindMatch) { reveals.append(match) }
    func show(_ matches: [FindMatch], current: Int?) { shown = (matches.count, current) }
    func clearHighlights() { cleared += 1; shown = nil }
    private(set) var backToLive = 0
    func scrollToLiveScreen() { backToLive += 1 }
}

@MainActor
final class FakeFindKeyboard: FindKeyboardHost {
    var terminalHasKeyboard = false
    var lent = false
    private(set) var held = false
    private(set) var given = 0

    func takeLentKeyboard() -> Bool {
        defer { lent = false }
        return lent
    }
    func holdTerminalKeyboard(_ held: Bool) { self.held = held }
    func giveTerminalKeyboard() {
        given += 1
        terminalHasKeyboard = true
    }
}

@MainActor
final class FindControllerTests: XCTestCase {
    private var terminal: FakeFindTerminal!
    private var scheduler: ManualFindScheduler!
    private var viewport: FakeFindViewport!
    private var keyboard: FakeFindKeyboard!
    private var find: FindController!

    override func setUp() async throws {
        terminal = FakeFindTerminal(cols: 30, rows: 5)
        for n in 0..<40 { terminal.print(n % 10 == 0 ? "error \(n)" : "fine \(n)") }
        (find, scheduler, viewport, keyboard) = makeFind(terminal)
    }

    private func makeFind(_ terminal: FakeFindTerminal) -> (FindController, ManualFindScheduler, FakeFindViewport, FakeFindKeyboard) {
        let scheduler = ManualFindScheduler()
        let worker = FindWorker(source: terminal, perform: { $0() })
        let find = FindController(worker: worker, scheduler: scheduler, deliver: { $0() })
        let viewport = FakeFindViewport()
        let keyboard = FakeFindKeyboard()
        find.viewport = viewport
        find.keyboard = keyboard
        return (find, scheduler, viewport, keyboard)
    }

    /// The last screen's rows (scroll-invariant numbers).
    private var liveRows: ClosedRange<Int> { terminal.liveTopRow...(terminal.liveTopRow + terminal.rows - 1) }

    private func type(_ text: String) {
        find.query.text = text
        scheduler.runAll()
    }

    // Keyboard and focus

    func testOpeningTakesTheKeyboardAndClosingGivesItBack() {
        keyboard.terminalHasKeyboard = true
        find.open()
        XCTAssertTrue(find.isOpen)
        XCTAssertTrue(find.fieldFocused, "typing goes to the field")
        XCTAssertTrue(keyboard.held, "the terminal can't take it back while open")
        find.close()
        XCTAssertFalse(find.isOpen)
        XCTAssertFalse(find.fieldFocused)
        XCTAssertFalse(keyboard.held)
        XCTAssertEqual(keyboard.given, 1)
        XCTAssertEqual(viewport.backToLive, 1, "back at the prompt to type")
    }

    func testAKeyboardThatWasDownStaysDown() {
        keyboard.terminalHasKeyboard = false
        find.open()
        XCTAssertTrue(find.fieldFocused, "the field still gets focus to type the query")
        find.close()
        XCTAssertEqual(keyboard.given, 0)
        XCTAssertEqual(viewport.backToLive, 0, "reading: the screen stays where the find left it")
    }

    func testTheKeyboardTheMenuLentCountsAsTheTerminals() {
        keyboard.lent = true  // the session menu put it away to open Find
        find.open()
        XCTAssertFalse(keyboard.lent, "the promise is the bar's now")
        find.close()
        XCTAssertEqual(keyboard.given, 1)
    }

    func testLeavingTheScreenClosesWithoutGivingItBackAndSaysItWasUp() {
        keyboard.terminalHasKeyboard = true
        find.open()
        XCTAssertTrue(find.close(restoreKeyboard: false))
        XCTAssertEqual(keyboard.given, 0)
        XCTAssertFalse(keyboard.held)
        XCTAssertFalse(find.close(restoreKeyboard: false), "already closed")
    }

    func testTheKeyboardKeyTogglesTheFieldWhileOpen() {
        find.open()
        find.toggleFieldFocus()
        XCTAssertFalse(find.fieldFocused)
        XCTAssertTrue(find.isOpen, "putting the keyboard away keeps the bar")
        find.toggleFieldFocus()
        XCTAssertTrue(find.fieldFocused)
    }

    // Matches

    func testTypingSearchesAndPicksTheBottomMostMatchOnScreen() {
        viewport.visible = liveRows
        find.open()
        type("error")
        XCTAssertEqual(find.matches.count, 4)
        XCTAssertEqual(find.status, .done)
        // None on the screen (rows 35-39): the nearest above it.
        XCTAssertEqual(find.current, 3)
        XCTAssertEqual(find.countText, "4 of 4")
        XCTAssertEqual(viewport.reveals.count, 1, "jumps to it")
        XCTAssertEqual(viewport.shown?.count, 4)
    }

    func testOnScreenMatchIsPreferred() {
        let firstError = terminal.linesTop + terminal.rows  // "error 0" (after the blank screen rows)
        viewport.visible = (firstError - 1)...(firstError + 3)
        find.open()
        type("error")
        XCTAssertEqual(find.current, 0)
    }

    func testNextAndPreviousWrapAround() {
        find.open()
        type("error")
        XCTAssertEqual(find.current, 3)
        find.next()
        XCTAssertEqual(find.current, 0, "past the newest: back to the oldest")
        find.previous()
        XCTAssertEqual(find.current, 3)
        find.submit()
        XCTAssertEqual(find.current, 2, "Return goes up")
        XCTAssertEqual(find.countText, "3 of 4")
    }

    func testNewOutputKeepsTheCurrentMatchAndNeverScrolls() {
        find.open()
        type("error")
        find.previous()
        let current = find.matches[find.current!]
        let reveals = viewport.reveals.count
        terminal.print("more", "error 40", "error 41")
        find.contentChanged()
        scheduler.runAll()
        XCTAssertEqual(find.matches.count, 6)
        XCTAssertEqual(find.matches[find.current!], current, "same match stays current")
        XCTAssertEqual(viewport.reveals.count, reveals, "no jump on new output")
        XCTAssertEqual(find.countText, "3 of 6")
    }

    func testCurrentMatchTrimmedAwayMovesToTheNextWithoutScrolling() {
        terminal.maxLines = 50
        find.open()
        type("error")
        find.next()  // the oldest: "error 0"
        XCTAssertEqual(find.current, 0)
        let reveals = viewport.reveals.count
        for n in 0..<12 { terminal.print("filler \(n)") }  // trims "error 0"
        find.contentChanged()
        scheduler.runAll()
        XCTAssertEqual(find.matches.count, 3)
        XCTAssertEqual(find.current, 0, "the next one after where it was")
        XCTAssertEqual(viewport.reveals.count, reveals)
    }

    func testOutputWhileClosedOrEmptyDoesNoWork() {
        terminal.print("error 99")
        find.contentChanged()
        XCTAssertTrue(scheduler.items.isEmpty)
        find.open()
        find.contentChanged()
        XCTAssertTrue(scheduler.items.isEmpty, "no query")
    }

    func testOutputArrivingInBurstsIsSearchedOnce() {
        find.open()
        type("error")
        let copied = terminal.copiedRows
        for _ in 0..<5 {
            terminal.print("x")
            find.contentChanged()
        }
        XCTAssertEqual(scheduler.items.count, 1)
        scheduler.runAll()
        XCTAssertLessThan(terminal.copiedRows - copied, 20, "incremental: the live screen and the new rows")
    }

    func testARedrawWithoutNewTextIsNotSearchedAgain() {
        find.open()
        type("error")
        find.contentChanged()  // a frame drawn, nothing new (a blinking cursor)
        scheduler.runAll()
        XCTAssertEqual(find.lastOutcome?.unchanged, true)
        XCTAssertEqual(find.matches.count, 4)
        terminal.setLive(4, "error now")
        find.contentChanged()
        scheduler.runAll()
        XCTAssertEqual(find.lastOutcome?.unchanged, false)
        XCTAssertEqual(find.matches.count, 5)
    }

    func testIndexSaysWhetherAnythingChanged() {
        let index = FindIndex()
        index.update(from: terminal)
        XCTAssertTrue(index.lastChanged)
        index.update(from: terminal)
        XCTAssertFalse(index.lastChanged)
        terminal.print("new")
        index.update(from: terminal)
        XCTAssertTrue(index.lastChanged)
    }

    func testBadRegexSaysSoAndClearsTheMatches() {
        find.open()
        type("error")
        find.query.regex = true
        type("error(")
        XCTAssertEqual(find.status, .invalidPattern)
        XCTAssertEqual(find.countText, "Bad pattern")
        XCTAssertTrue(find.matches.isEmpty)
        XCTAssertNil(viewport.shown)
    }

    func testCaseToggleSearchesAgain() {
        terminal.print("ERROR 50")
        find.open()
        type("error")
        XCTAssertEqual(find.matches.count, 5)
        find.query.caseSensitive = true
        scheduler.runAll()
        XCTAssertEqual(find.matches.count, 4)
    }

    func testNoMatchesAndEmptyQuery() {
        find.open()
        type("nothing like this")
        XCTAssertEqual(find.countText, "No matches")
        type("")
        XCTAssertNil(find.countText)
        XCTAssertEqual(find.status, .idle)
    }

    func testClosingForgetsMatchesButKeepsTheQueryForNextTime() {
        find.open()
        type("error")
        find.close()
        XCTAssertTrue(find.matches.isEmpty)
        XCTAssertNil(find.countText)
        XCTAssertGreaterThan(viewport.cleared, 0)
        find.open()
        XCTAssertEqual(find.query.text, "error")
        scheduler.runAll()
        XCTAssertEqual(find.matches.count, 4)
    }

    func testEachSessionHasItsOwnFind() {
        let other = FakeFindTerminal(cols: 30, rows: 5)
        other.print("error A", "nothing")
        let (otherFind, otherScheduler, _, otherKeyboard) = makeFind(other)
        find.open()
        type("error")
        otherFind.open()
        otherFind.query.text = "nothing"
        otherScheduler.runAll()
        XCTAssertEqual(find.matches.count, 4)
        XCTAssertEqual(find.query.text, "error")
        XCTAssertEqual(otherFind.matches.count, 1)
        otherFind.close()
        XCTAssertTrue(find.isOpen, "closing one leaves the other")
        XCTAssertEqual(otherKeyboard.given, 0)
        XCTAssertTrue(keyboard.held)
    }

    func testPickRules() {
        func m(_ row: Int) -> FindMatch { FindMatch(segments: [FindSegment(row: row, columns: 0..<1)]) }
        let matches = [m(2), m(10), m(11), m(30)]
        XCTAssertEqual(FindController.pick(in: matches, visible: 9...20), 2, "bottom-most on screen")
        XCTAssertEqual(FindController.pick(in: matches, visible: 12...20), 2, "nearest above")
        XCTAssertEqual(FindController.pick(in: matches, visible: 0...1), 0, "else first below")
        XCTAssertEqual(FindController.pick(in: matches, visible: nil), 3)
        XCTAssertNil(FindController.pick(in: [], visible: 0...1))
        XCTAssertEqual(FindController.keep(m(11), in: matches), 2)
        XCTAssertEqual(FindController.keep(m(12), in: matches), 3, "gone: the next after it")
        XCTAssertEqual(FindController.keep(m(40), in: matches), 3, "nothing after: the last")
    }

    func testHighlightLookupStartsAtTheFirstMatchReachingTheRow() {
        let wrapped = FindMatch(segments: [FindSegment(row: 4, columns: 8..<10), FindSegment(row: 5, columns: 0..<3)])
        let matches = [FindMatch(segments: [FindSegment(row: 1, columns: 0..<2)]), wrapped,
                       FindMatch(segments: [FindSegment(row: 9, columns: 0..<2)])]
        XCTAssertEqual(FindHighlightPresenter.firstIndex(in: matches, endingAtOrAfter: 5), 1)
        XCTAssertEqual(FindHighlightPresenter.firstIndex(in: matches, endingAtOrAfter: 6), 2)
        XCTAssertEqual(FindHighlightPresenter.firstIndex(in: matches, endingAtOrAfter: 0), 0)
        XCTAssertEqual(FindHighlightPresenter.firstIndex(in: matches, endingAtOrAfter: 10), 3)
    }
}

final class FindNotesTests: XCTestCase {
    func testMoshNoteShowsBeforeTypingAndWhenAFinishedSearchFindsNothing() {
        XCTAssertTrue(FindNotes.showsMoshNote(isMosh: true, queryIsEmpty: true, hasMatches: false, isSearching: false))
        XCTAssertTrue(FindNotes.showsMoshNote(isMosh: true, queryIsEmpty: false, hasMatches: false, isSearching: false))
        XCTAssertFalse(FindNotes.showsMoshNote(isMosh: true, queryIsEmpty: false, hasMatches: false, isSearching: true),
                       "not while the search is still running")
        XCTAssertFalse(FindNotes.showsMoshNote(isMosh: true, queryIsEmpty: false, hasMatches: true, isSearching: false))
        XCTAssertFalse(FindNotes.showsMoshNote(isMosh: false, queryIsEmpty: false, hasMatches: false, isSearching: false),
                       "an SSH session has its history: nothing to explain")
    }
}
