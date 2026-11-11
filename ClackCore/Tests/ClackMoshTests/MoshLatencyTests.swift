import Foundation
import ClackTransport
import XCTest
@testable import ClackMosh

/// Keystroke-to-echo latency while typing on the LAN, and how many server diffs had to
/// be skipped because they were based on a state we no longer hold. (Loss, reordering
/// and slow links: MoshLiveTests and HostScreensTests.)
final class MoshLatencyTests: XCTestCase {
    func testTypingEchoLatency() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let transport = try await server.connectMosh(command: "stty -icanon -echo; cat")
        let screen = HeadlessScreen.attach(transport.events)
        var latencies: [Double] = []
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var typed = ""
        for (i, ch) in alphabet.enumerated() {
            typed.append(ch)
            let started = Date()
            try await transport.send(Data(String(ch).utf8))
            let expected = typed
            try await screen.wait(for: "echo of \(i)", timeout: 5) { $0.text.contains(expected) }
            latencies.append(Date().timeIntervalSince(started) * 1000)
            // Typing cadence: ~ a fast typist, so frames overlap acks.
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        let stats = await transport.sessionStats
        let srtt = await transport.currentSRTT
        let sorted = latencies.sorted()
        let p50 = sorted[sorted.count / 2], p90 = sorted[Int(Double(sorted.count) * 0.9)], worst = sorted.last!
        print(String(format: "[latency] keystroke->echo ms: p50 %.0f p90 %.0f max %.0f; srtt %.1f; applied %d, skipped-old-state %d, duplicates %d",
                     p50, p90, worst, srtt, stats.diffsApplied, stats.diffsSkippedOldState, stats.duplicateStates))
        // With mosh's 100 ms delayed ack, half the frames were skipped and the worst echo
        // was ~220 ms on a ~7 ms LAN; with immediate acks there are no skips.
        XCTAssertLessThan(worst, 400, "no echo stalls (a skipped frame waits for the server's RTO + 100 ms fallback)")
        XCTAssertLessThanOrEqual(stats.diffsSkippedOldState, 3, "frames based on a state we no longer hold (only expected after packet loss)")
        await transport.close()
    }
}
