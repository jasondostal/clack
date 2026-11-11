import Foundation
import SwiftTerm
import ClackTransport
import XCTest
@testable import ClackMosh

/// Holding more than one host state: the repair path, and what it buys under loss and
/// reordering (offline, FakeMoshServer on a virtual clock).
final class HostScreensTests: XCTestCase {
    // MARK: Repair bytes

    /// Random mosh-like frames: positioned text with colours and styles, erases, wide
    /// characters, modes and titles.
    private func randomFrame(_ rng: inout SeededRandom, cols: Int, rows: Int) -> Data {
        var s = ""
        let words = ["alpha", "βeta", "日本語", "x", "  ", "wide界", "tab\tstop", "end"]
        for _ in 0..<(3 + Int(rng.below(10))) {
            let row = 1 + Int(rng.below(UInt64(rows)))
            let col = 1 + Int(rng.below(UInt64(cols)))
            s += "\u{1b}[\(row);\(col)H"
            switch rng.below(6) {
            case 0: s += "\u{1b}[0;1;3\(rng.below(8));4\(rng.below(8))m"
            case 1: s += "\u{1b}[0;38;5;\(rng.below(256));48;2;\(rng.below(256));10;20m"
            case 2: s += "\u{1b}[0;4;7m"
            case 3: s += "\u{1b}[0m"
            case 4: s += "\u{1b}[K"
            default: s += "\u{1b}[\(1 + rng.below(5))X"
            }
            s += words[Int(rng.below(UInt64(words.count)))]
        }
        if rng.chance(0.3) { s += rng.chance(0.5) ? "\u{1b}[?25l" : "\u{1b}[?25h" }
        if rng.chance(0.2) { s += rng.chance(0.5) ? "\u{1b}[?2004h" : "\u{1b}[?2004l" }
        if rng.chance(0.2) { s += ["\u{1b}[?1000h", "\u{1b}[?1002h", "\u{1b}[?1003l", "\u{1b}[?1006h"][Int(rng.below(4))] }
        if rng.chance(0.2) { s += "\u{1b}]0;title \(rng.below(100))\u{07}" }
        if rng.chance(0.1) { s += "\u{1b}[?5h" } else if rng.chance(0.1) { s += "\u{1b}[?5l" }
        if rng.chance(0.2) { s += "\u{1b}[\(rows);\(cols)Hz" } // pending wrap at the last cell
        if rng.chance(0.1) { s += "\u{1b}[\(rows / 2);\(cols)H界" } // wide char that must wrap
        return Data(s.utf8)
    }

    func testRepairTurnsAnyScreenIntoAnyOther() throws {
        var rng = SeededRandom(seed: 42)
        for round in 0..<300 {
            let screens = HostScreens(cols: 40, rows: 12)
            // Build a common history, then two divergent futures from it.
            var chain: [Data] = []
            for _ in 0..<3 { chain.append(randomFrame(&rng, cols: 40, rows: 12)) }
            for (i, frame) in chain.enumerated() {
                _ = screens.apply(old: UInt64(i), new: UInt64(i + 1), host: [.hostBytes(frame)])
            }
            // The display moves on to state 4; the server then sends 2 -> 5.
            _ = screens.apply(old: 3, new: 4, host: [.hostBytes(randomFrame(&rng, cols: 40, rows: 12))])
            XCTAssertTrue(screens.holds(2))
            let repair = screens.apply(old: 2, new: 5, host: [.hostBytes(randomFrame(&rng, cols: 40, rows: 12))])
            XCTAssertFalse(repair.isEmpty)
            XCTAssertEqual(screens.stats.repairs, 1)
            XCTAssertNil(screens.displayDifference(), "round \(round): display differs from the exact screen after repair")
            XCTAssertEqual(screens.stats.repairMismatches, 0, "round \(round)")
            XCTAssertNil(screens.cloneDifference(), "round \(round): clone")
            if screens.stats.repairMismatches > 0 { break }
        }
    }

    func testSiblingStatesStayHeldAfterARepair() {
        // The race the held states exist for: A->B applied, then A->C (prospective
        // resend), then B->D (the server got our ack of B), then C->E.
        let screens = HostScreens(cols: 20, rows: 5)
        _ = screens.apply(old: 0, new: 1, host: [.hostBytes(Data("$ ".utf8))])        // A = 1
        _ = screens.apply(old: 1, new: 2, host: [.hostBytes(Data("a".utf8))])         // B
        _ = screens.apply(old: 1, new: 3, host: [.hostBytes(Data("ab".utf8))])        // C, from A
        XCTAssertTrue(screens.holds(2), "B is still held after applying C on A")
        _ = screens.apply(old: 2, new: 4, host: [.hostBytes(Data("bc".utf8))])        // D, from B
        XCTAssertTrue(screens.holds(3))
        _ = screens.apply(old: 3, new: 5, host: [.hostBytes(Data("cd".utf8))])        // E, from C
        XCTAssertNil(screens.displayDifference())
        XCTAssertTrue(screens.screenRow(0).hasPrefix("$ abcd"), screens.screenRow(0))
        XCTAssertEqual(screens.stats.repairs, 3)
        XCTAssertEqual(screens.stats.repairMismatches, 0)
        // throwaway = 3: the server may still diff against 3, 4 or 5, whatever their lineage.
        screens.forget(before: 3)
        XCTAssertTrue(screens.holds(3))
        XCTAssertTrue(screens.holds(4), "a sibling branch numbered after throwaway stays")
        XCTAssertTrue(screens.holds(5))
        screens.forget(before: 5)
        XCTAssertFalse(screens.holds(3))
        XCTAssertFalse(screens.holds(4))
        XCTAssertTrue(screens.holds(5))
        XCTAssertNil(screens.displayDifference())
    }

    func testRepairBytesReproduceTheScreenInAFreshAppTerminal() throws {
        // The app's terminal (not ours) must end up identical too: feed it exactly what
        // the transport emits and compare against an independently built truth.
        var rng = SeededRandom(seed: 7)
        for _ in 0..<100 {
            let screens = HostScreens(cols: 30, rows: 8)
            let app = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 30, rows: 8, scrollback: 100))
            let truth = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 30, rows: 8, scrollback: 0))
            let f1 = randomFrame(&rng, cols: 30, rows: 8), f2 = randomFrame(&rng, cols: 30, rows: 8), f3 = randomFrame(&rng, cols: 30, rows: 8)
            app.feed(byteArray: [UInt8](screens.apply(old: 0, new: 1, host: [.hostBytes(f1)])))
            app.feed(byteArray: [UInt8](screens.apply(old: 1, new: 2, host: [.hostBytes(f2)])))
            app.feed(byteArray: [UInt8](screens.apply(old: 1, new: 3, host: [.hostBytes(f3)])))
            truth.feed(byteArray: [UInt8](f1) + [UInt8](f3))
            XCTAssertEqual(SimHarness.screenText(app), SimHarness.screenText(truth))
            XCTAssertEqual(app.getCursorLocation().x, truth.getCursorLocation().x)
            XCTAssertEqual(app.getCursorLocation().y, truth.getCursorLocation().y)
            for row in 0..<8 {
                for col in 0..<30 {
                    XCTAssertEqual(app.getCharData(col: col, row: row)?.attribute, truth.getCharData(col: col, row: row)?.attribute,
                                   "attribute at \(col),\(row)")
                }
            }
        }
    }

    /// Which rows continue the row above (soft wraps) is part of the screen: the app's
    /// terminal reflows and selects by it, and the prediction engine finds wrapped shell
    /// lines by it. Repairs must set and clear it, in the app's terminal too.
    func testRepairReproducesSoftWraps() {
        func flags(_ t: Terminal) -> [Bool] { (0..<t.rows).map { t.getLine(row: $0)?.isWrapped == true } }
        let long = String(repeating: "abcdefghij", count: 5)
        let cases: [(base: String, display: String, server: String)] = [
            ("$ ", long, "\r\n" + long),                       // the display wraps rows 0-1; the truth wraps 1-2
            ("$ " + long, "\r\nshort", "\u{1b}[3;1Hxyz"),     // keep row 1's wrap, drop nothing
            ("\u{1b}[2;1H" + long + long, "\u{1b}[H\u{1b}[2J", "zz"), // truth keeps two wraps the display cleared
            ("$ ", "\u{1b}[2;1H" + long, "\u{1b}[5;1H日本語" + long), // wraps with wide characters around them
        ]
        for (i, c) in cases.enumerated() {
            let screens = HostScreens(cols: 20, rows: 8)
            let app = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 20, rows: 8, scrollback: 50))
            let truth = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: 20, rows: 8, scrollback: 0))
            app.feed(byteArray: [UInt8](screens.apply(old: 0, new: 1, host: [.hostBytes(Data(c.base.utf8))])))
            app.feed(byteArray: [UInt8](screens.apply(old: 1, new: 2, host: [.hostBytes(Data(c.display.utf8))])))
            app.feed(byteArray: [UInt8](screens.apply(old: 1, new: 3, host: [.hostBytes(Data(c.server.utf8))])))
            truth.feed(text: c.base + c.server)
            XCTAssertEqual(screens.stats.repairs, 1)
            XCTAssertNil(screens.displayDifference(), "case \(i)")
            XCTAssertEqual(flags(app), flags(truth), "case \(i): the app's wrapped rows")
            XCTAssertEqual(SimHarness.screenText(app), SimHarness.screenText(truth), "case \(i)")
            XCTAssertNil(screens.cloneDifference(), "case \(i): a clone from blank has the same wraps")
        }
    }

    func testSingleStateModeHoldsOnlyNewest() {
        let screens = HostScreens(cols: 20, rows: 5, holdOlderStates: false)
        _ = screens.apply(old: 0, new: 1, host: [.hostBytes(Data("a".utf8))])
        _ = screens.apply(old: 1, new: 2, host: [.hostBytes(Data("b".utf8))])
        XCTAssertTrue(screens.holds(2))
        XCTAssertFalse(screens.holds(1))
    }

    func testForgetsStatesBeforeThrowaway() {
        let screens = HostScreens(cols: 20, rows: 5)
        for i in 0..<5 { _ = screens.apply(old: UInt64(i), new: UInt64(i + 1), host: [.hostBytes(Data("\(i)".utf8))]) }
        XCTAssertTrue(screens.holds(1))
        screens.forget(before: 3)
        XCTAssertFalse(screens.holds(1))
        XCTAssertFalse(screens.holds(2))
        XCTAssertTrue(screens.holds(3))
        XCTAssertTrue(screens.holds(5))
    }

    func testNoRepairsAcrossALocalResizeUntilTheServerRedraws() {
        let screens = HostScreens(cols: 20, rows: 5)
        _ = screens.apply(old: 0, new: 1, host: [.hostBytes(Data("a".utf8))])
        _ = screens.apply(old: 1, new: 2, host: [.hostBytes(Data("b".utf8))])
        screens.resizeDisplay(cols: 30, rows: 6)
        XCTAssertFalse(screens.holds(1), "display and base were resized at different points")
        _ = screens.apply(old: 2, new: 3, host: [.resize(width: 30, height: 6), .hostBytes(Data("\u{1b}[H\u{1b}[2Jredraw".utf8))])
        _ = screens.apply(old: 3, new: 4, host: [.hostBytes(Data("c".utf8))])
        XCTAssertTrue(screens.holds(3))
    }

    // MARK: Loss and reordering: single state vs held states

    struct TypingResult {
        var truthLatencies: [UInt64] = []
        var skipped = 0
        var appliedToOlder = 0
        var repairs = 0
        var repairMismatches = 0
        var matched = false
        var p50: UInt64 { percentile(0.5) }
        var p90: UInt64 { percentile(0.9) }
        var worst: UInt64 { truthLatencies.max() ?? 0 }
        func percentile(_ p: Double) -> UInt64 {
            let s = truthLatencies.sorted()
            return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))]
        }
        /// Keystrokes whose echo took longer than `limit`.
        func stalls(over limit: UInt64) -> Int { truthLatencies.filter { $0 > limit }.count }
    }

    /// Types `count` characters at `interval` ms into the fake shell and measures how long
    /// each takes to appear in the app's terminal (server truth only: predictions off).
    static func typing(link: LinkProfile, hold: Bool, seed: UInt64, count: Int = 120, interval: UInt64 = 70) throws -> TypingResult {
        let h = try SimHarness(link: link, seed: seed, holdOlderStates: hold, prediction: .never)
        h.advance(3000)
        var result = TypingResult()
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
        var typed = ""
        var pending: [(text: String, at: UInt64)] = []
        func drain() {
            let deadline = h.now + 30_000
            while let first = pending.first, h.now < deadline {
                h.advance(until: deadline - h.now) { h in h.truthRow(h.truthCursor.y).hasPrefix(first.text) }
                while let next = pending.first, h.truthRow(h.truthCursor.y).hasPrefix(next.text) {
                    result.truthLatencies.append(h.now - next.at)
                    pending.removeFirst()
                }
            }
            for p in pending { result.truthLatencies.append(h.now - p.at) }
            if !pending.isEmpty {
                print("STUCK hold=\(hold) seed=\(seed) waiting for \(pending[0].text.debugDescription)\n app: \(h.truthRow(h.truthCursor.y).debugDescription) cursor \(h.truthCursor)\n srv: \(h.serverScreen.split(separator: "\n").map(String.init).filter { $0.hasPrefix("$") }.debugDescription)\n client \(h.client.session.stats) remote \(h.client.session.remoteNum)\n server \(h.server.stats) userNum \(h.server.userNum)")
            }
            pending.removeAll()
        }
        for i in 0..<count {
            let ch = alphabet[i % alphabet.count]
            if typed.count >= 60 {
                // ^U: start a fresh line (after the last line's echoes are in).
                drain()
                h.type("\u{15}")
                typed = ""
                h.advance(until: 30_000) { $0.truthRow($0.truthCursor.y).hasPrefix("$  ") }
            }
            typed.append(ch)
            h.type(String(ch))
            pending.append(("$ " + typed, h.now))
            let until = h.now + interval
            while h.now < until {
                h.advance(until: until - h.now) { h in
                    pending.first.map { h.truthRow(h.truthCursor.y).hasPrefix($0.text) } ?? false
                }
                while let first = pending.first, h.truthRow(h.truthCursor.y).hasPrefix(first.text) {
                    result.truthLatencies.append(h.now - first.at)
                    pending.removeFirst()
                }
                if pending.isEmpty || h.now >= until { break }
            }
        }
        drain()
        h.advance(3000)
        result.skipped = h.client.session.stats.diffsSkippedOldState
        result.appliedToOlder = h.client.session.stats.diffsAppliedToOlderState
        result.repairs = h.client.screens.stats.repairs
        result.repairMismatches = h.client.screens.stats.repairMismatches
        result.matched = h.appScreen == h.serverScreen
        return result
    }

    func testHeldStatesBeatSingleStateUnderLossAndReordering() throws {
        let rtt: UInt64 = 200
        let profiles: [(String, LinkProfile)] = [
            ("clean", LinkProfile.rtt(rtt)),
            ("5% loss", LinkProfile.rtt(rtt, loss: 0.05)),
            ("20% loss", LinkProfile.rtt(rtt, loss: 0.20)),
            ("reorder", LinkProfile(oneWay: rtt / 2, reorder: 0.25, reorderExtra: 60)),
        ]
        let stallLimit = rtt + 150
        var lines: [String] = []
        var totals = (single: 0, held: 0)
        for (name, profile) in profiles {
            var single = TypingResult(), held = TypingResult()
            for seed in UInt64(1)...4 {
                let s = try Self.typing(link: profile, hold: false, seed: seed)
                let m = try Self.typing(link: profile, hold: true, seed: seed)
                XCTAssertTrue(s.matched, "\(name) single seed \(seed): screen converged")
                XCTAssertTrue(m.matched, "\(name) held seed \(seed): screen converged")
                XCTAssertEqual(m.repairMismatches, 0)
                single.truthLatencies += s.truthLatencies; single.skipped += s.skipped
                held.truthLatencies += m.truthLatencies; held.skipped += m.skipped
                held.appliedToOlder += m.appliedToOlder; held.repairs += m.repairs
            }
            totals.single += single.stalls(over: stallLimit)
            totals.held += held.stalls(over: stallLimit)
            lines.append(String(format: "%-9@ single: p50 %4d p90 %4d max %5d stalls>%dms %3d skipped %4d | held: p50 %4d p90 %4d max %5d stalls %3d skipped %4d older-base %4d",
                                name as NSString, single.p50, single.p90, single.worst, stallLimit, single.stalls(over: stallLimit), single.skipped,
                                held.p50, held.p90, held.worst, held.stalls(over: stallLimit), held.skipped, held.appliedToOlder))
            if name == "clean" {
                XCTAssertLessThan(held.skipped, single.skipped, "clean \(rtt) ms link: prospective resends no longer skipped")
                XCTAssertLessThanOrEqual(held.p90, single.p90)
            }
        }
        print("[hold-states] RTT \(rtt) ms, 4 seeds x 120 keystrokes at 70 ms, truth latency ms:\n" + lines.joined(separator: "\n"))
        XCTAssertLessThan(totals.held, totals.single, "fewer echo stalls overall with held states")
    }
}
