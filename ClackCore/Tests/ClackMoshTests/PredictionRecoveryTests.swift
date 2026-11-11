import Foundation
import XCTest
@testable import ClackMosh

/// How fast instant typing comes back after a barrier (Enter): the keys typed after
/// Enter that are not shown at once, at several RTTs.
final class PredictionRecoveryTests: XCTestCase {
    struct Recovery {
        /// Keys after Enter before the first of an unbroken run of instantly shown keys.
        var keysUntilInstant: Int
        /// Time from Enter to the first key of that run being typed.
        var msUntilInstant: UInt64
        var delays: [UInt64]
    }

    /// Clears the screen, runs `echo x`, then keeps typing at `interval` ms per key
    /// starting `interval` ms after Enter. The new prompt is on row 2.
    static func measureRecovery(rtt: UInt64, interval: UInt64, loss: Double = 0, seed: UInt64 = 7,
                                keys: Int = 40, log: SimHarness.ViolationLog? = nil) throws -> Recovery {
        let h = try SimHarness(link: .rtt(rtt, loss: loss), seed: seed)
        let watch = log ?? SimHarness.ViolationLog()
        h.onStep = { watch.items += $0.predictionViolations() }
        h.advance(5000)
        for ch in "clear" { h.type(String(ch)); h.advance(150) }
        h.type("\r")
        h.settle()
        // Earn confidence on the first line, as a user would have.
        for ch in "echo x" { h.type(String(ch)); h.advance(interval) }
        let text = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".prefix(keys))
        let row = 2, start = 2
        var typedAt: [UInt64] = []
        var visibleAt: [UInt64?] = Array(repeating: nil, count: text.count)
        h.onStep = { h in
            watch.items += h.predictionViolations()
            let visible = Array(h.visibleRow(row))
            for i in 0..<typedAt.count where visibleAt[i] == nil && visible[start + i] == text[i] { visibleAt[i] = h.now }
        }
        h.type("\r")
        let enterAt = h.now
        h.advance(interval)
        for ch in text {
            typedAt.append(h.now)
            h.type(String(ch))
            h.advance(interval)
        }
        h.advance(until: 30_000) { _ in visibleAt.allSatisfy { $0 != nil } }
        let delays = (0..<text.count).map { (visibleAt[$0] ?? h.now) - typedAt[$0] }
        var first = delays.count
        while first > 0 && delays[first - 1] == 0 { first -= 1 }
        h.onStep = { watch.items += $0.predictionViolations() }
        h.type("\u{15}")
        h.settle()
        XCTAssertTrue(h.overlay.isEmpty)
        XCTAssertEqual(h.appScreen, h.serverScreen)
        return Recovery(keysUntilInstant: first, msUntilInstant: first < typedAt.count ? typedAt[first] - enterAt : 0,
                        delays: delays)
    }

    func testKeysUntilInstantAfterEnter() throws {
        var lines: [String] = []
        for interval: UInt64 in [100, 200] {
            for rtt: UInt64 in [100, 300, 600] {
                let log = SimHarness.ViolationLog()
                let r = try Self.measureRecovery(rtt: rtt, interval: interval, log: log)
                XCTAssertEqual(log.items, [], "RTT \(rtt)")
                // The protocol's floor: the first key after Enter reaches the server half an
                // RTT later (after up to one client frame interval, SRTT/2), its echo comes
                // back after up to one server frame interval. Anything typed before that
                // cannot be confirmed; everything after must be instant.
                let frame = min(max(rtt / 2, 20), 250)
                let bound = Int((rtt + 2 * frame + 150 + interval - 1) / interval) + 1
                XCTAssertLessThanOrEqual(r.keysUntilInstant, bound, "RTT \(rtt), \(interval) ms/key: \(r.delays)")
                lines.append(String(format: "RTT %4d, a key every %3d ms: %2d keys (%5d ms after Enter) until typing is instant; delays %@",
                                    rtt, interval, r.keysUntilInstant, r.msUntilInstant,
                                    r.delays.prefix(16).map(String.init).joined(separator: " ")))
            }
        }
        print("[recovery] keys typed after Enter before typing is instant again:\n" + lines.joined(separator: "\n"))
    }
}
