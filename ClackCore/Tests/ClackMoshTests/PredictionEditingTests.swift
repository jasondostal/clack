import Foundation
import SwiftTerm
import XCTest
@testable import ClackMosh

/// Line editing predicted the way a shell will do it: insertions and deletions in the
/// middle of a line, the right margin and wrapping, non-ASCII text, and the cases where a
/// program is not a line editor. The real client core against FakeMoshServer's
/// readline-like shell on a virtual clock. Every step is checked twice: the overlay rules
/// (`predictionViolations`) and the oracle, which knows what the server's screen will be
/// after each key and so catches any drawn prediction that will turn out wrong.
final class PredictionEditingTests: XCTestCase {
    static let left = "\u{1b}OD", right = "\u{1b}OC", up = "\u{1b}OA", backspace = "\u{7f}"

    private func harness(rtt: UInt64, loss: Double = 0, seed: UInt64 = 1, cols: Int = 80, rows: Int = 24,
                         prediction: PredictionDisplay = .adaptive) throws -> (SimHarness, SimHarness.ViolationLog) {
        let h = try SimHarness(link: .rtt(rtt, loss: loss), seed: seed, cols: cols, rows: rows, prediction: prediction)
        h.oracle = ScreenOracle(cols: cols, rows: rows)
        let log = h.watchPredictions()
        h.advance(5000)
        return (h, log)
    }

    /// Types each key, `interval` ms apart; returns for each whether the whole screen
    /// showed its effect the moment it was typed.
    @discardableResult
    private func type(_ h: SimHarness, _ keys: [String], interval: UInt64 = 150) -> [Bool] {
        var instant: [Bool] = []
        for key in keys {
            h.type(key)
            instant.append(h.showsEverythingTyped)
            h.advance(interval)
        }
        return instant
    }

    private func chars(_ s: String) -> [String] { s.map(String.init) }

    private func runLine(_ h: SimHarness, _ text: String) {
        type(h, chars(text) + ["\r"])
        h.settle()
    }

    private func assertQuiescent(_ h: SimHarness, _ log: SimHarness.ViolationLog, _ what: String = "",
                                 file: StaticString = #filePath, line: UInt = #line) {
        h.settle()
        XCTAssertTrue(h.overlay.isEmpty, "\(what): overlay empty after quiescence: \(h.overlay)", file: file, line: line)
        XCTAssertEqual(h.appScreen, h.serverScreen, "\(what): truth matches the server", file: file, line: line)
        XCTAssertEqual(h.mirrorScreen, h.appScreen, file: file, line: line)
        XCTAssertEqual(Array(log.items.prefix(5)), [], "\(what): \(log.items.count) violations", file: file, line: line)
    }

    // MARK: Mid-line editing

    func testMidLineInsertAndDeleteAreInstant() throws {
        var table: [String] = []
        for rtt: UInt64 in [200, 500, 1000] {
            for loss in [0.0, 0.1] {
                let what = "RTT \(rtt) loss \(loss)"
                let (h, log) = try harness(rtt: rtt, loss: loss, seed: rtt + UInt64(loss * 100))
                runLine(h, "clear")
                let warm = type(h, chars("echo hello world"))
                XCTAssertTrue(warm.suffix(4).allSatisfy { $0 }, "\(what): typing at the end is instant once confident: \(warm)")
                // Into the middle: before "world", insert, delete, move right, insert again.
                let edit = [String](repeating: Self.left, count: 5) + chars("big ") + [Self.backspace, Self.backspace]
                    + [Self.right, Self.right] + chars("X") + [Self.backspace] + chars("é")
                let instant = type(h, edit)
                XCTAssertEqual(instant, Array(repeating: true, count: edit.count), "\(what): every mid-line key instant")
                XCTAssertTrue(h.visibleRow(0).hasPrefix("$ echo hello biwoérld "), h.visibleRow(0))
                type(h, ["\r"])
                assertQuiescent(h, log, what)
                XCTAssertTrue(h.appScreen.contains("\nhello biwoérld"), h.appScreen)
                table.append("\(what): \(instant.filter { $0 }.count)/\(edit.count) mid-line keys instant, \(h.client.predictor.stats.wrong) wrong")
            }
        }
        print("[prediction] mid-line editing:\n" + table.joined(separator: "\n"))
    }

    func testHistoryRecallThenMidLineEdit() throws {
        for rtt: UInt64 in [200, 500, 1000] {
            let (h, log) = try harness(rtt: rtt)
            runLine(h, "clear")
            runLine(h, "echo first line")
            // Up recalls the line (a barrier); the keys after it are replayed onto the
            // recalled line as soon as it arrives and drawn once the server confirms one.
            let keys = [Self.up] + [String](repeating: Self.left, count: 4) + chars("big ") + [Self.backspace]
                + chars("ger ") + [Self.left, Self.left] + chars("ZZ")
            let instant = type(h, keys, interval: 120)
            XCTAssertFalse(instant[0], "Up is not predicted")
            XCTAssertTrue(instant.suffix(3).allSatisfy { $0 }, "RTT \(rtt): instant again a round trip after the recall: \(instant)")
            type(h, ["\r"])
            assertQuiescent(h, log, "RTT \(rtt)")
            XCTAssertTrue(h.appScreen.contains("\nfirst biggeZZr line"), h.appScreen)
        }
    }

    // MARK: The right margin

    func testTypingAndBackspacingAcrossTheRightMarginIsInstant() throws {
        for rtt: UInt64 in [200, 500, 1000] {
            for loss in [0.0, 0.1] {
                let what = "RTT \(rtt) loss \(loss)"
                let (h, log) = try harness(rtt: rtt, loss: loss, seed: 3 + rtt, cols: 30, rows: 12)
                runLine(h, "clear")
                let text = "echo " + String(repeating: "abcdefghij", count: 7)
                let typed = type(h, chars(text), interval: 100)
                let firstInstant = typed.firstIndex(of: true) ?? typed.count
                XCTAssertTrue(typed[firstInstant...].allSatisfy { $0 }, "\(what): instant across both margins: \(typed)")
                XCTAssertLessThan(firstInstant, 20)
                XCTAssertEqual(h.visibleCursor.y, 2, "the line is on its third row")
                // Back across both wraps, then insert at the start of the second row.
                let back = type(h, [String](repeating: Self.backspace, count: 50), interval: 100)
                XCTAssertTrue(back.allSatisfy { $0 }, "\(what): backspace across the wraps instant: \(back)")
                XCTAssertEqual(h.visibleCursor.y, 0)
                type(h, chars("0123456789012345678901234567890123"), interval: 100)
                type(h, [String](repeating: Self.left, count: 10) + chars("<>"), interval: 100)
                let mid = type(h, chars("[]"), interval: 100)
                XCTAssertEqual(mid, [true, true], "\(what): insertion that pushes text across a wrap")
                type(h, ["\u{15}"])
                assertQuiescent(h, log, what)
            }
        }
    }

    func testWrapAtTheBottomRowIsNotDrawnUntilTheScrollArrives() throws {
        let (h, log) = try harness(rtt: 400, cols: 30, rows: 8)
        runLine(h, "seq 12")
        XCTAssertEqual(h.truthCursor.y, 7, "the prompt is on the bottom row")
        let instant = type(h, chars("echo " + String(repeating: "x", count: 40)), interval: 100)
        // 28 characters fit on the bottom row; the 29th scrolls the screen, which is not
        // predicted: the keys after it wait for the server, then are instant again.
        XCTAssertTrue(instant[10..<27].allSatisfy { $0 }, "\(instant)")
        XCTAssertFalse(instant[28], "the key that scrolls is not drawn")
        XCTAssertTrue(instant.suffix(4).allSatisfy { $0 }, "instant again after the scroll arrives: \(instant)")
        XCTAssertEqual(h.client.predictor.stats.wrong, 0, "nothing was predicted wrong")
        type(h, ["\u{15}"])
        assertQuiescent(h, log)
    }

    // MARK: Characters

    func testWideCharactersAreNotPredictedAndTypingRecovers() throws {
        let (h, log) = try harness(rtt: 400)
        runLine(h, "clear")
        type(h, chars("echo abc"))
        var drawnWide = false
        let watch = h.onStep
        h.onStep = { h in
            watch?(h)
            if h.overlay.cells.contains(where: { $0.text == "日" || $0.text == "😀" }) { drawnWide = true }
        }
        let instant = type(h, ["日", "😀"] + chars("defghij"), interval: 150)
        XCTAssertFalse(drawnWide)
        XCTAssertFalse(instant[0] || instant[1])
        XCTAssertTrue(instant.suffix(2).allSatisfy { $0 }, "\(instant)")
        type(h, ["\r"])
        assertQuiescent(h, log)
        XCTAssertTrue(h.appScreen.contains("abc日") && h.appScreen.contains("defghij"), h.appScreen)
    }

    func testNarrowWhitelistIsOneColumnInSwiftTerm() {
        var checked = 0
        for v in UInt32(0xA0)...UInt32(0x4FF) {
            guard let scalar = Unicode.Scalar(v), PredictionEngine.isNarrowText(scalar) else { continue }
            let t = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 10, rows: 2, scrollback: 0))
            t.feed(text: "a" + String(scalar))
            XCTAssertEqual(t.getCursorLocation().x, 2, String(format: "U+%04X", v))
            checked += 1
        }
        for v: UInt32 in [0x2013, 0x2014, 0x2018, 0x2019, 0x201A, 0x201C, 0x201D, 0x201E, 0x2026] {
            let t = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 10, rows: 2, scrollback: 0))
            t.feed(text: "a" + String(Unicode.Scalar(v)!))
            XCTAssertEqual(t.getCursorLocation().x, 2, String(format: "U+%04X", v))
        }
        XCTAssertGreaterThan(checked, 800)
        for wide in ["日", "😀", "\u{301}", "\u{AD}", "\u{200B}", "한"] {
            XCTAssertFalse(PredictionEngine.isNarrowText(wide.unicodeScalars.first!), wide.debugDescription)
        }
        XCTAssertEqual(PredictionEngine.parse(Data("é日e\u{301}".utf8)),
                       [.text("é"), .barrier(.other), .text("e"), .barrier(.other)])
    }

    // MARK: Not a line editor, or not the line we predicted

    func testTabCompletionReplacesTheLine() throws {
        for rtt: UInt64 in [200, 600] {
            let (h, log) = try harness(rtt: rtt)
            runLine(h, "clear")
            type(h, chars("ec"))
            let instant = type(h, ["\t"] + chars("hi there my friend"), interval: 120)
            XCTAssertFalse(instant[0])
            XCTAssertTrue(instant.last!, "\(instant)")
            type(h, ["\r"])
            assertQuiescent(h, log)
            XCTAssertTrue(h.appScreen.contains("\nhi there my friend"), h.appScreen)
        }
    }

    func testBracketedPasteIsNotDrawnAndTypingRecovers() throws {
        let (h, log) = try harness(rtt: 400)
        runLine(h, "clear")
        type(h, chars("echo "))
        var drawnPaste = false
        let watch = h.onStep
        h.onStep = { h in
            watch?(h)
            if h.overlay.cells.contains(where: { $0.text == "P" }) { drawnPaste = true }
        }
        h.type("\u{1b}[200~PASTED text\u{1b}[201~")
        let instant = type(h, chars(" and more typing"), interval: 120)
        XCTAssertFalse(drawnPaste, "pasted text is not predicted")
        XCTAssertTrue(instant.suffix(4).allSatisfy { $0 }, "\(instant)")
        type(h, ["\r"])
        assertQuiescent(h, log)
        XCTAssertTrue(h.appScreen.contains("\nPASTED text and more typing"), h.appScreen)
    }

    /// Records, at each step, whether a prediction was drawn while no confirmation had come
    /// since the last wrong one: that must never happen.
    private func watchRetreat(_ h: SimHarness) -> SimHarness.ViolationLog {
        let log = SimHarness.ViolationLog()
        var lastWrong = h.client.predictor.stats.wrong, lastConfirmed = h.client.predictor.stats.confirmed
        var confirmedSinceWrong = true
        let watch = h.onStep
        h.onStep = { h in
            watch?(h)
            let stats = h.client.predictor.stats
            if stats.wrong > lastWrong {
                confirmedSinceWrong = false
                if !h.overlay.isEmpty && stats.confirmed == lastConfirmed {
                    log.items.append("t=\(h.now) still drawn on the step that proved a prediction wrong: \(h.overlay)")
                }
            } else if stats.confirmed > lastConfirmed {
                confirmedSinceWrong = true
            }
            if !confirmedSinceWrong && !h.overlay.isEmpty {
                log.items.append("t=\(h.now) drawn after a wrong prediction before any confirmation")
            }
            lastWrong = stats.wrong
            lastConfirmed = stats.confirmed
        }
        return log
    }

    func testViInsertModeRetreatsWhenWrongAndRecovers() throws {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        let retreat = watchRetreat(h)
        h.advance(5000)
        for key in chars("vi") + ["\r"] { h.type(key); h.advance(150) }
        h.advance(1500)
        type(h, ["i"])
        h.advance(1500)
        // The "i" was predicted as text and proved wrong; typing earns confidence again.
        var typed: [Bool] = []
        for (i, key) in chars("hello world").enumerated() {
            h.type(key)
            typed.append(h.visibleRow(0).hasPrefix(String("hello world".prefix(i + 1))))
            h.advance(150)
        }
        XCTAssertTrue(typed.suffix(3).allSatisfy { $0 }, "\(typed)")
        // Mid-line insertion in vi shifts the line like a shell: predicted.
        type(h, [String](repeating: Self.left, count: 5))
        h.advance(1500)
        type(h, chars("big "))
        let wrongBefore = h.client.predictor.stats.wrong
        // vi will not backspace over text that was there before this insert: the
        // prediction (a line editor would) is wrong once, then nothing is drawn until
        // the server confirms again.
        type(h, [String](repeating: Self.backspace, count: 6), interval: 100)
        h.advance(2000)
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, wrongBefore)
        type(h, chars("again"))
        h.type("\u{1b}")
        h.advance(1500)
        for key in chars(":q") + ["\r"] { h.type(key); h.advance(150) }
        h.advance(until: 10_000) { $0.truthRow($0.truthCursor.y).hasPrefix("$ ") }
        h.settle()
        XCTAssertTrue(h.overlay.isEmpty)
        XCTAssertEqual(h.appScreen, h.serverScreen)
        XCTAssertEqual(log.items, [])
        XCTAssertEqual(retreat.items, [])
    }

    func testProgramThatMovesTheCursorAfterEachKeyIsNeverDrawn() throws {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        let retreat = watchRetreat(h)
        h.advance(5000)
        for ch in "echo warm" { h.type(String(ch)); h.advance(150) }
        h.type("\r")
        h.settle()
        for key in chars("jumpy") + ["\r"] { h.type(key); h.advance(150) }
        h.advance(until: 10_000) { $0.truthCursor.y == 11 && $0.overlay.isEmpty }
        var drawn = 0
        let watch = h.onStep
        h.onStep = { h in watch?(h); if !h.overlay.isEmpty { drawn += 1 } }
        type(h, chars("abcdefghijklmnop"))
        h.advance(3000)
        XCTAssertEqual(drawn, 0, "never confirmed, never drawn")
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, 0)
        h.onStep = watch
        type(h, ["\r"])
        h.settle()
        XCTAssertEqual(h.appScreen, h.serverScreen)
        XCTAssertEqual(log.items, [])
        XCTAssertEqual(retreat.items, [])
    }

    func testEchoOffPromptAfterConfidenceShowsNothing() throws {
        let (h, log) = try harness(rtt: 500)
        runLine(h, "clear")
        runLine(h, "echo warm")
        // pw Enter is a barrier: nothing typed at the password prompt is ever confirmed.
        for key in chars("pw") + ["\r"] { h.type(key); h.advance(150) }
        h.advance(until: 10_000) { $0.truthRow($0.truthCursor.y).hasPrefix("Password:") && $0.overlay.isEmpty }
        var shown = 0
        let watch = h.onStep
        h.onStep = { h in watch?(h); if !h.overlay.isEmpty { shown += 1 } }
        type(h, chars("hunter2") + [Self.left, Self.backspace] + chars("x"))
        h.advance(3000)
        XCTAssertEqual(shown, 0)
        h.onStep = watch
        type(h, ["\r"])
        assertQuiescent(h, log)
        XCTAssertFalse(h.appScreen.contains("hunter"))
    }

    func testResizeMidLinePredictionDropsItAtOnce() throws {
        let (h, log) = try harness(rtt: 500)
        runLine(h, "clear")
        type(h, chars("echo abcdef"))
        type(h, [Self.left, Self.left] + chars("XY"))
        XCTAssertFalse(h.overlay.isEmpty)
        h.resize(cols: 60, rows: 20)
        XCTAssertTrue(h.overlay.isEmpty, "the resize drops the overlay at once")
        let after = type(h, chars("zzz"))
        h.advance(3000)
        XCTAssertFalse(after[0])
        type(h, ["\u{15}"])
        assertQuiescent(h, log)
    }
}
