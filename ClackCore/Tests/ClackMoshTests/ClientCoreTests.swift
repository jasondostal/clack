import Foundation
import ClackTransport
import XCTest
@testable import ClackMosh

/// MoshClient against FakeMoshServer on a virtual clock: link health, roaming decisions,
/// closing. No network.
final class ClientCoreTests: XCTestCase {
    func testHarnessEchoAndMirrorMatchServer() throws {
        let h = try SimHarness(link: .rtt(40))
        h.advance(1000)
        h.type("echo hi\r")
        h.settle()
        XCTAssertTrue(h.appScreen.contains("$ echo hi"), h.appScreen)
        XCTAssertTrue(h.appScreen.contains("\nhi"), h.appScreen)
        XCTAssertEqual(h.appScreen, h.serverScreen)
        XCTAssertEqual(h.mirrorScreen, h.appScreen, "the core's mirror is the app's screen")
    }

    // MARK: Connectivity

    func testStallAfterSilenceThenLiveOnContact() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(2000)
        XCTAssertTrue(h.connectivity.isEmpty, "no event while healthy")
        h.server.paused = true
        let lastContact = h.client.session.lastHeard
        // Heartbeats would have come every 3 s; 6.5 s of silence is the threshold.
        h.advance(lastContact + 6400 - h.now)
        XCTAssertTrue(h.connectivity.isEmpty, "not stalled before 6.5 s: \(h.connectivity)")
        h.advance(200)
        XCTAssertEqual(h.connectivity.count, 1)
        XCTAssertEqual(h.connectivity.first?.at ?? 0, lastContact + 6501, accuracy: 2)
        guard case .stalled(let since)? = h.connectivity.first?.change else { return XCTFail("expected .stalled") }
        XCTAssertEqual(since.timeIntervalSince1970 * 1000, Double(lastContact), accuracy: 0.5, "since = last contact")
        h.advance(20_000)
        XCTAssertEqual(h.connectivity.count, 1, "no repeated .stalled")
        h.server.paused = false
        h.advance(4000)
        XCTAssertEqual(h.connectivity.count, 2)
        XCTAssertEqual(h.connectivity.last?.change, .live)
        h.advance(10_000)
        XCTAssertEqual(h.connectivity.count, 2, "no repeated .live")
    }

    func testNoConnectivityEventsAfterClose() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(1000)
        h.close()
        h.advance(500)
        XCTAssertTrue(h.finished)
        h.server.paused = true
        h.advance(20_000)
        XCTAssertTrue(h.connectivity.isEmpty)
        XCTAssertTrue(h.client.service(now: h.now).connectivity.isEmpty)
    }

    // MARK: Closing

    func testCloseWithLiveServerFinishesOnAck() throws {
        let h = try SimHarness(link: .rtt(100))
        h.advance(1000)
        let started = h.now
        h.close()
        h.advance(until: 10_000) { $0.finished }
        XCTAssertTrue(h.finished)
        XCTAssertTrue(h.client.session.shutdownAcknowledged)
        XCTAssertLessThan(h.now - started, 400, "about one RTT")
    }

    func testCloseWithSilentServerIsBounded() throws {
        let h = try SimHarness(link: .rtt(100))
        h.advance(1000)
        h.server.paused = true
        h.advance(1000) // silent, but not yet "stalled"
        let started = h.now
        h.close()
        h.advance(until: 20_000) { $0.finished }
        XCTAssertTrue(h.finished)
        XCTAssertFalse(h.client.session.shutdownAcknowledged)
        // Whichever comes first: mosh's 16 tries (at the frame interval) or 4 x RTO.
        XCTAssertLessThanOrEqual(h.now - started, MoshClient.Timing.maxCloseWait)
    }

    func testCloseWaitIsCappedOnASlowLink() throws {
        let h = try SimHarness(link: .rtt(900))
        h.advance(5000)
        h.server.paused = true
        h.advance(500)
        let started = h.now
        h.close()
        h.advance(until: 20_000) { $0.finished }
        XCTAssertTrue(h.finished)
        XCTAssertLessThanOrEqual(h.now - started, MoshClient.Timing.maxCloseWait, "not mosh's 10 s")
        XCTAssertGreaterThanOrEqual(h.now - started, MoshClient.Timing.minCloseWait)
    }

    func testCloseWhenStalledReturnsAtOnce() throws {
        let h = try SimHarness(link: .rtt(100))
        h.advance(1000)
        h.server.paused = true
        h.advance(8000)
        XCTAssertTrue(h.client.isStalled)
        let effects = h.client.close(now: h.now)
        XCTAssertTrue(effects.finished, "no waiting when nobody is listening")
        XCTAssertFalse(effects.datagrams.isEmpty, "but one shutdown datagram still goes out")
    }

    func testAbandonSendsShutdown() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(1000)
        let datagrams = h.client.abandon(now: h.now)
        XCTAssertFalse(datagrams.isEmpty)
        for d in datagrams { h.server.receive(d, now: h.now + 10) }
        XCTAssertTrue(h.server.clientShutdown, "the server sees a shutdown request")
    }

    // MARK: Roaming

    func testPathChangeRoamsAtOnce() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(2000)
        XCTAssertTrue(h.roams.isEmpty)
        h.pathChanged()
        XCTAssertEqual(h.roams, [h.now], "a fresh socket immediately, not after 10 s")
    }

    func testBlindHopsBackOffWhileServerIsSilent() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(1000)
        h.server.paused = true
        let start = h.now
        h.advance(200_000)
        let offsets = h.roams.map { Double($0 - start) / 1000 }
        // mosh's rule hops every 10 s forever; ours: 10, then 20, 40, 60, 60... s apart.
        XCTAssertGreaterThanOrEqual(offsets.count, 4)
        XCTAssertLessThanOrEqual(offsets.count, 6, "\(offsets)")
        let gaps = zip(offsets.dropFirst(), offsets).map { $0 - $1 }
        for (i, gap) in gaps.enumerated() {
            let expected = Double(min(10 << (i + 1), 60))
            XCTAssertEqual(gap, expected, accuracy: 1.5, "gap \(i): \(offsets)")
        }
        // Contact resets the backoff.
        h.server.paused = false
        h.advance(5000)
        XCTAssertEqual(h.connectivity.last?.change, .live)
    }

    func testFailedSocketRetriesWithBackoff() throws {
        let h = try SimHarness(link: .rtt(20))
        h.advance(1000)
        h.server.paused = true
        var retries: [UInt64] = []
        let start = h.now
        // Every new socket fails at once (no route).
        _ = h.client.linkFailed(now: h.now)
        while h.now - start < 70_000 {
            let before = h.roams.count
            h.advance(100)
            if h.roams.count > before {
                retries.append(h.now - start)
                _ = h.client.linkFailed(now: h.now)
            }
        }
        // 1, 2, 4, 8 s apart, then never closer than the blind-hop interval (was: every second).
        let gaps = zip(retries.dropFirst(), retries).map { Int(($0 - $1 + 500) / 1000) }
        XCTAssertEqual(Array(gaps.prefix(3)), [2, 4, 8], "\(retries)")
        XCTAssertTrue(gaps.dropFirst(3).allSatisfy { $0 >= 10 }, "\(gaps)")
        XCTAssertLessThanOrEqual(retries.count, 9, "\(retries)")
    }

    func testDatagramTooBigFallsBack() throws {
        let h = try SimHarness()
        XCTAssertEqual(h.client.session.datagramBudget, MoshSession.ipv6DatagramBudget)
        h.client.datagramTooBig()
        XCTAssertEqual(h.client.session.datagramBudget, MoshSession.fallbackDatagramBudget)
        let paste = Data((0..<3000).map { _ in UInt8.random(in: 0x21...0x7e) })
        _ = h.client.userInput(paste, now: h.now + 1)
        let datagrams = h.client.service(now: h.now + 1000).datagrams
        XCTAssertGreaterThan(datagrams.count, 3)
        XCTAssertTrue(datagrams.allSatisfy { $0.count <= MoshSession.fallbackDatagramBudget })
    }

    func testEndpointBudgets() {
        XCTAssertEqual(MoshEndpoint(host: "192.0.2.7", port: 60001).datagramBudget, 1252)
        XCTAssertEqual(MoshEndpoint(host: "2001:db8::7", port: 60001).datagramBudget, 1216)
        XCTAssertEqual(MoshEndpoint(host: "example.invalid", port: 60001).datagramBudget, 1216, "unknown family: the safe size")
        XCTAssertEqual(MoshEndpoint(host: "2001:db8::7", port: 1).family, .ipv6)
    }
}
