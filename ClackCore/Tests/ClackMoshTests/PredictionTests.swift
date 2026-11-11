import Foundation
import XCTest
@testable import ClackMosh

/// Predictive local echo: the real client core (MoshClient + PredictionEngine) against
/// FakeMoshServer and its scripted shell, on a virtual clock with simulated latency and
/// loss. Every test watches the overlay after every simulation step (see
/// `SimHarness.predictionViolations`) and ends with the overlay empty and the app's
/// screen equal to the server program's.
final class PredictionTests: XCTestCase {
    // MARK: Helpers

    struct EchoTiming {
        var visible: [UInt64] = []
        var truth: [UInt64] = []
        var flaggedSeen = false
        var shownSeen = false
    }

    /// Types `text` at `interval` ms per key on the current line and records, per key,
    /// how long until it is visible (truth or overlay) and until the truth shows it.
    private func typeAndTime(_ h: SimHarness, _ text: String, interval: UInt64, log: SimHarness.ViolationLog) -> EchoTiming {
        let row = h.truthCursor.y, start = h.truthCursor.x
        let chars = Array(text)
        var typedAt: [UInt64] = []
        var visibleAt: [UInt64?] = Array(repeating: nil, count: chars.count)
        var truthAt: [UInt64?] = Array(repeating: nil, count: chars.count)
        var timing = EchoTiming()
        let observe: (SimHarness) -> Void = { h in
            log.items += h.predictionViolations()
            let visible = Array(h.visibleRow(row)), truth = Array(h.truthRow(row))
            if !h.overlay.cells.isEmpty && h.outputEvents >= h.overlay.afterOutput {
                timing.shownSeen = true
                if h.overlay.cells.contains(where: \.flagged) { timing.flaggedSeen = true }
            }
            for i in 0..<typedAt.count {
                if visibleAt[i] == nil, visible[start + i] == chars[i] { visibleAt[i] = h.now }
                if truthAt[i] == nil, truth[start + i] == chars[i] { truthAt[i] = h.now }
            }
        }
        h.onStep = observe
        for ch in chars {
            typedAt.append(h.now)
            h.type(String(ch))
            h.advance(interval)
        }
        h.advance(until: 30_000) { _ in truthAt.allSatisfy { $0 != nil } }
        h.onStep = { h in log.items += h.predictionViolations() }
        for i in 0..<chars.count {
            timing.visible.append((visibleAt[i] ?? h.now) - typedAt[i])
            timing.truth.append((truthAt[i] ?? h.now) - typedAt[i])
        }
        return timing
    }

    /// Types a line slowly and runs it, so the next line starts from a settled screen.
    private func run(_ h: SimHarness, _ line: String) {
        for ch in line { h.type(String(ch)); h.advance(120) }
        h.type("\r")
        h.settle()
    }

    private func assertQuiescent(_ h: SimHarness, _ log: SimHarness.ViolationLog, file: StaticString = #filePath, line: UInt = #line) {
        h.settle()
        XCTAssertTrue(h.overlay.isEmpty, "overlay empty after quiescence: \(h.overlay)", file: file, line: line)
        XCTAssertEqual(h.appScreen, h.serverScreen, "truth matches the server", file: file, line: line)
        XCTAssertEqual(h.mirrorScreen, h.appScreen, file: file, line: line)
        XCTAssertEqual(log.items, [], "overlay invariants", file: file, line: line)
    }

    private static func median(_ values: [UInt64]) -> UInt64 { values.sorted()[values.count / 2] }

    // MARK: Latency

    func testTypingIsInstantAndTruthTakesTheRTT() throws {
        var table: [String] = []
        for rtt: UInt64 in [200, 500, 1000] {
            for loss in [0.0, 0.1] {
                let h = try SimHarness(link: .rtt(rtt, loss: loss), seed: rtt + UInt64(loss * 100))
                let log = h.watchPredictions()
                h.advance(5000)
                let timing = typeAndTime(h, "echo_hello_world,typed.fast", interval: 100, log: log)
                // Before the server confirms the first prediction of a fresh line nothing is
                // shown (confidence is earned); from then on keys show at once.
                let firstInstant = timing.visible.firstIndex(of: 0) ?? timing.visible.count
                let after = Array(timing.visible[firstInstant...])
                XCTAssertGreaterThan(after.count, timing.visible.count / 2, "RTT \(rtt) loss \(loss): most keys predicted (\(timing.visible))")
                XCTAssertTrue(after.allSatisfy { $0 == 0 }, "RTT \(rtt) loss \(loss): once confident, every key is visible at once: \(timing.visible)")
                let truthMedian = Self.median(timing.truth)
                XCTAssertGreaterThanOrEqual(truthMedian, rtt, "the server's echo cannot beat the RTT")
                XCTAssertLessThan(truthMedian, rtt + rtt / 2 + 100, "RTT \(rtt) loss \(loss): truth arrives in about one RTT: \(timing.truth)")
                XCTAssertTrue(timing.shownSeen)
                XCTAssertTrue(timing.flaggedSeen, "slow link: unconfirmed predictions are flagged")
                h.type("\r")
                assertQuiescent(h, log)
                table.append(String(format: "RTT %4d loss %2.0f%%: visible median %3d ms (first %d keys wait for confidence, max %4d) | truth median %4d max %4d",
                                    rtt, loss * 100, Self.median(timing.visible), firstInstant, timing.visible.max()!, truthMedian, timing.truth.max()!))
            }
        }
        print("[prediction] keystroke -> visible vs keystroke -> server echo:\n" + table.joined(separator: "\n"))
    }

    // MARK: Echo off

    func testNothingIsShownAtAPasswordPrompt() throws {
        let h = try SimHarness(link: .rtt(500))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "pw", interval: 150, log: log)
        h.type("\r")
        h.advance(until: 10_000) { $0.truthRow($0.truthCursor.y).hasPrefix("Password:") }
        var shown: [String] = []
        let confirmedBefore = h.client.predictor.stats.confirmed
        h.onStep = { h in
            log.items += h.predictionViolations()
            if !h.overlay.isEmpty { shown.append("t=\(h.now) \(h.overlay)") }
        }
        for ch in "hunter2-secret" { h.type(String(ch)); h.advance(150) }
        h.advance(3000)
        XCTAssertEqual(shown, [], "no prediction (or cursor move) is ever shown for echo-off input")
        XCTAssertGreaterThan(h.client.predictor.stats.predicted, 0, "it did predict, tentatively")
        XCTAssertEqual(h.client.predictor.stats.confirmed, confirmedBefore, "and never earned credit")
        XCTAssertFalse(h.truthRow(h.truthCursor.y).contains("hunter"))
        h.type("\r")
        h.advance(until: 10_000) { $0.appScreen.contains("ok") }
        assertQuiescent(h, log)
        XCTAssertFalse(h.appScreen.contains("hunter"))
        // Predictions come back afterwards.
        let timing = typeAndTime(h, "echo after", interval: 120, log: log)
        XCTAssertTrue(timing.visible.contains(0), "\(timing.visible)")
        h.type("\r")
        assertQuiescent(h, log)
    }

    // MARK: Adversarial

    func testTabCompletion() throws {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "ec", interval: 300, log: log)
        h.type("\t")
        h.type("h")
        h.type("i")
        h.advance(2000)
        XCTAssertTrue(h.truthRow(h.truthCursor.y).hasPrefix("$ echo hi"), h.truthRow(h.truthCursor.y))
        h.type("\r")
        assertQuiescent(h, log)
        XCTAssertTrue(h.appScreen.contains("\nhi "), h.appScreen)
    }

    /// The server redraws on its own (no input from us) while predictions are pending.
    private func serverActsMidPrediction(_ command: String, file: StaticString = #filePath, line: UInt = #line) throws -> SimHarness {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        let start = h.now
        h.type(command + "\r")
        h.advance(1000)
        _ = typeAndTime(h, "a", interval: 50, log: log)  // confirms the new line's epoch
        h.advance(start + 1550 - h.now)
        var shownDuringEvent = false
        h.onStep = { h in
            log.items += h.predictionViolations()
            if !h.overlay.cells.isEmpty { shownDuringEvent = true }
        }
        for ch in "bcdef" { h.type(String(ch)); h.advance(40) }
        h.advance(3000)
        XCTAssertTrue(shownDuringEvent, "predictions were up when the server acted", file: file, line: line)
        h.type("\u{15}")
        assertQuiescent(h, log, file: file, line: line)
        return h
    }

    func testServerRedrawsTheLineElsewhere() throws {
        let h = try serverActsMidPrediction("bg 1500")
        XCTAssertTrue(h.appScreen.contains("[1]+  Done"))
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, 0, "the moved line killed the pending predictions")
    }

    func testServerJumpsTheCursor() throws {
        let h = try serverActsMidPrediction("jump 1500")
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, 0)
    }

    func testServerOverwritesPredictedCells() throws {
        let h = try serverActsMidPrediction("rewrite 1500")
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, 0)
    }

    func testResizeMidPrediction() throws {
        let h = try SimHarness(link: .rtt(500))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "ab", interval: 600, log: log)
        h.type("c")
        h.type("d")
        XCTAssertFalse(h.overlay.cells.isEmpty, "predictions up")
        h.resize(cols: 100, rows: 30)
        XCTAssertTrue(h.overlay.isEmpty, "a resize clears the overlay at once")
        h.advance(3000)
        h.type("\u{15}")
        assertQuiescent(h, log)
    }

    func testFullScreenProgramTakesOver() throws {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "v", interval: 600, log: log)
        h.type("i")            // predicted and shown: the epoch is confirmed
        h.type("\r")           // vi starts and paints a whole new screen
        h.advance(until: 10_000) { $0.truthRow(1).hasPrefix("~") }
        XCTAssertTrue(h.overlay.isEmpty, "the shell line's predictions are gone with the shell's screen")
        h.type("i")            // vi: insert mode, not an echo
        h.advance(1500)
        let timing = typeAndTime(h, "hello", interval: 150, log: log)
        XCTAssertTrue(h.truthRow(0).hasPrefix("hello"), h.truthRow(0))
        XCTAssertGreaterThan(h.client.predictor.stats.wrong, 0, "the 'i' was predicted as text and judged wrong")
        h.type("\u{1b}")
        h.advance(1500)
        h.type(":q\r")
        h.advance(until: 10_000) { $0.truthRow($0.truthCursor.y).hasPrefix("$ ") }
        assertQuiescent(h, log)
        _ = timing
    }

    func testBackspaceAndArrowsWithinTypedText() throws {
        let h = try SimHarness(link: .rtt(400))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "abcd", interval: 500, log: log)
        h.send(Data([0x7f]))
        h.send(Data([0x7f]))
        XCTAssertTrue(h.visibleRow(h.truthCursor.y).hasPrefix("$ ab  "), "erases predicted at once: \(h.visibleRow(h.truthCursor.y))")
        XCTAssertEqual(h.visibleCursor.x, 4)
        h.send(Data("\u{1b}OD".utf8))
        XCTAssertEqual(h.visibleCursor.x, 3, "left arrow moves the predicted cursor")
        h.send(Data("\u{1b}OC".utf8))
        XCTAssertEqual(h.visibleCursor.x, 4)
        h.send(Data("\u{1b}OC".utf8))       // beyond what we typed: not predicted
        h.send(Data("\u{1b}OD\u{1b}OD".utf8))
        h.type("X")                          // mid-line insert: not predicted
        h.advance(3000)
        XCTAssertTrue(h.truthRow(h.truthCursor.y).hasPrefix("$ Xab"), h.truthRow(h.truthCursor.y))
        h.type("\u{15}")
        assertQuiescent(h, log)
    }

    func testSlowEchoNeverShowsWrongCharacters() throws {
        let h = try SimHarness(link: .rtt(30))
        let log = h.watchPredictions()
        h.advance(3000)
        run(h, "slow")
        _ = typeAndTime(h, "abcdef", interval: 100, log: log)
        h.type("\u{15}")
        assertQuiescent(h, log)
    }

    // MARK: Display modes

    func testNeverModePredictsNothing() throws {
        let h = try SimHarness(link: .rtt(500), prediction: .never)
        let log = h.watchPredictions()
        h.advance(3000)
        let timing = typeAndTime(h, "echo_abc", interval: 200, log: log)
        XCTAssertFalse(timing.shownSeen)
        XCTAssertEqual(h.client.predictor.stats.predicted, 0)
        XCTAssertGreaterThanOrEqual(timing.visible.min()!, 500)
    }

    func testAdaptiveHidesOnFastLinksAndAlwaysShows() throws {
        let fast = try SimHarness(link: .rtt(10))
        let log = fast.watchPredictions()
        fast.advance(3000)
        run(fast, "echo warm")
        let quiet = typeAndTime(fast, "echo abc", interval: 100, log: log)
        XCTAssertFalse(quiet.shownSeen, "adaptive: nothing extra on a 10 ms link")
        XCTAssertGreaterThan(fast.client.predictor.stats.confirmed, 0, "predictions still run and earn confidence")

        let always = try SimHarness(link: .rtt(10), prediction: .always)
        let log2 = always.watchPredictions()
        always.advance(3000)
        run(always, "echo warm")
        let shown = typeAndTime(always, "echo abc", interval: 100, log: log2)
        XCTAssertTrue(shown.shownSeen, "always: shown even on a fast link")
        XCTAssertFalse(shown.flaggedSeen, "but not underlined on a fast link")
        always.type("\u{15}")
        assertQuiescent(always, log2)
    }

    func testFlaggingFollowsSRTT() throws {
        let medium = try SimHarness(link: .rtt(80))
        let log = medium.watchPredictions()
        medium.advance(5000)
        run(medium, "echo warm")
        let t = typeAndTime(medium, "echo abcdefgh", interval: 30, log: log)
        XCTAssertTrue(t.shownSeen, "80 ms RTT: shown (SRTT above 60 ms)")
        XCTAssertFalse(t.flaggedSeen, "but not underlined (SRTT at or below 100 ms)")
        medium.type("\u{15}")
        assertQuiescent(medium, log)
    }

    func testOverlayCarriesItsOutputSequence() throws {
        let h = try SimHarness(link: .rtt(400))
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "a", interval: 600, log: SimHarness.ViolationLog())
        h.type("b")
        XCTAssertFalse(h.overlay.cells.isEmpty)
        XCTAssertEqual(h.overlay.afterOutput, h.outputEvents, "valid for the screen the app has now")
    }

    func testOverlayCarriesTheResizesItWasMadeAfter() throws {
        let h = try SimHarness(link: .rtt(400))
        h.advance(3000)
        run(h, "echo warm")
        _ = typeAndTime(h, "a", interval: 600, log: SimHarness.ViolationLog())
        h.type("b")
        XCTAssertFalse(h.overlay.cells.isEmpty)
        XCTAssertEqual(h.overlay.afterResizes, 0)
        h.resize(cols: 70, rows: 20)
        XCTAssertTrue(h.overlay.cells.isEmpty, "a resize drops the run")
        XCTAssertEqual(h.overlay.afterResizes, 1, "and the empty overlay says it is after the resize")
        h.settle()
        h.type("\u{15}")
        h.settle()
    }
}
