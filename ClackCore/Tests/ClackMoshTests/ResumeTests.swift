import Foundation
import SwiftTerm
import ClackTransport
import XCTest
@testable import ClackMosh

/// A Keychain stand-in. It can make the process "die" inside a save: before the write is
/// durable (it is lost) or after (it is kept); either way the save throws and the test
/// kills the client at once.
final class MemoryResumeStore: MoshResumeStore, @unchecked Sendable {
    struct Died: Error {}
    private(set) var secrets: [UUID: MoshResumeSecret] = [:]
    private(set) var saves = 0
    /// Die in the save that makes `saves` reach this number.
    var dieAtSave: (count: Int, durable: Bool)?
    private(set) var died = false

    func load(sessionID: UUID) throws -> MoshResumeSecret? { secrets[sessionID] }

    func save(_ secret: MoshResumeSecret) throws {
        saves += 1
        if let die = dieAtSave, saves >= die.count {
            dieAtSave = nil
            died = true
            if die.durable { secrets[secret.sessionID] = secret }
            throw Died()
        }
        secrets[secret.sessionID] = secret
    }

    /// For tests that must get past the library's own checks.
    func overwrite(_ secret: MoshResumeSecret) { secrets[secret.sessionID] = secret }
    func clearDeath() { died = false }
}

/// Suspending a session and continuing it in a new client object, offline: the real client
/// core against FakeMoshServer (which keeps sent states, detaches and follows addresses as
/// mosh-server does) on a virtual clock.
final class ResumeTests: XCTestCase {
    private func run(_ h: SimHarness, _ line: String, interval: UInt64 = 120) {
        for ch in line { h.type(String(ch)); h.advance(interval) }
        h.type("\r")
    }

    /// Waits for the resumed client to get the server's answer, then for quiet.
    private func settleResumed(_ h: SimHarness, file: StaticString = #filePath, line: UInt = #line) {
        h.advance(until: 20_000) { $0.resumed || $0.finished }
        XCTAssertTrue(h.resumed, "resumed: \(String(describing: h.failure))", file: file, line: line)
        h.settle()
    }

    private func assertConverged(_ h: SimHarness, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        h.settle()
        XCTAssertEqual(h.appScreen, h.serverScreen, "\(what): the app shows the server's screen", file: file, line: line)
        XCTAssertEqual(h.mirrorScreen, h.appScreen, "\(what)", file: file, line: line)
        XCTAssertNil(h.client.screens.displayDifference(), "\(what): mirror equals the exact newest state", file: file, line: line)
        XCTAssertEqual(h.server.prefixViolations, 0, "\(what): never a user state that does not extend the last", file: file, line: line)
        XCTAssertEqual(h.server.numberReuses, 0, "\(what): never a user state number reused", file: file, line: line)
        XCTAssertEqual(Set(h.sentSequenceNumbers).count, h.sentSequenceNumbers.count, "\(what): no sequence number twice",
                       file: file, line: line)
    }

    // MARK: Consistency

    func testSuspendAtManyPointsAndResumeInANewClient() throws {
        var rng = SeededRandom(seed: 11)
        var lines: [String] = []
        for point in 0..<24 {
            let h = try SimHarness(link: .rtt(300, loss: 0.05), seed: 100 + UInt64(point))
            let store = MemoryResumeStore()
            h.advance(3000)
            run(h, "echo one")
            h.settle()
            // Start a burst of output (40 lines over several frames) and something typed,
            // and suspend somewhere in the middle of it.
            run(h, "seq 150")
            for ch in "echo two" { h.type(String(ch)); h.advance(30) }
            h.advance(rng.below(1500))
            let snapshot = try h.suspend(store: store)
            h.advance(200 + rng.below(20_000))
            try h.resume(snapshot, store: store)
            // Before the server has said anything: the app shows exactly the state we hold.
            XCTAssertNil(h.client.screens.displayDifference(), "point \(point): restored the newest held state")
            XCTAssertEqual(h.appScreen, h.mirrorScreen, "point \(point)")
            settleResumed(h)
            h.type("\r")
            run(h, "echo three")
            assertConverged(h, "point \(point)")
            XCTAssertTrue(h.appScreen.contains("\ntwo"), "the input typed before the suspension ran: \(h.appScreen)")
            XCTAssertTrue(h.appScreen.contains("\nthree"), h.appScreen)
            XCTAssertEqual(h.server.app.history.filter { $0 == "echo two" }.count, 1, "exactly once")
            lines.append("point \(point): \(snapshot.state.count) bytes of state")
        }
        print("[resume] suspend points:\n" + lines.joined(separator: "\n"))
    }

    func testRepeatedSuspendAndResumeInOneSession() throws {
        let h = try SimHarness(link: .rtt(200, loss: 0.1), seed: 5)
        let store = MemoryResumeStore()
        var rng = SeededRandom(seed: 6)
        h.advance(3000)
        for cycle in 1...10 {
            run(h, "echo cycle\(cycle)", interval: 60)
            h.advance(rng.below(600))   // sometimes before the echo, sometimes after
            let snapshot = try h.suspend(store: store)
            h.advance(100 + rng.below(60_000))
            try h.resume(snapshot, store: store, contactTimeout: 30_000)
            settleResumed(h)
        }
        assertConverged(h)
        XCTAssertEqual(h.server.app.history, (1...10).map { "echo cycle\($0)" }, "every command ran once, in order")
        XCTAssertEqual(store.secrets.values.first?.generation, 10, "each resume diverged once")
    }

    func testInputTypedButNotAcknowledgedIsDeliveredOnce() throws {
        let h = try SimHarness(link: .rtt(400), seed: 3)
        let store = MemoryResumeStore()
        h.advance(3000)
        for ch in "echo pending" { h.type(String(ch)); h.advance(5) }
        h.type("\r")
        h.advance(10)   // on its way, not acknowledged
        let snapshot = try h.suspend(store: store)
        h.advance(30_000)
        try h.resume(snapshot, store: store)
        settleResumed(h)
        assertConverged(h)
        XCTAssertEqual(h.server.app.history, ["echo pending"])
        XCTAssertEqual(h.appScreen.components(separatedBy: "\npending").count, 2, h.appScreen)
    }

    // MARK: Long silences and failures

    func testLongSilenceBeforeResume() throws {
        for (name, silence) in [("2 min", UInt64(120_000)), ("1 h", 3_600_000), ("3 days", 3 * 86_400_000)] {
            let h = try SimHarness(link: .rtt(250, loss: 0.05), seed: 9)
            h.server.networkTimeout = 7 * 86_400_000
            let store = MemoryResumeStore()
            h.advance(3000)
            run(h, "echo before")
            h.settle()
            let snapshot = try h.suspend(store: store)
            let heartbeats = h.server.stats.heartbeats
            h.advance(silence)
            // The server sends heartbeats for 40 s after it last heard us, then detaches.
            XCTAssertLessThanOrEqual(h.server.stats.heartbeats - heartbeats, 14, name)
            XCTAssertFalse(h.server.exited, name)
            try h.resume(snapshot, store: store)
            settleResumed(h)
            run(h, "echo after")
            assertConverged(h, name)
            XCTAssertTrue(h.appScreen.contains("\nafter"), name)
        }
    }

    func testResumeAfterTheServerTimedOutFailsWithinTheBound() throws {
        let h = try SimHarness(link: .rtt(250), seed: 9)
        h.server.networkTimeout = 7 * 86_400_000
        let store = MemoryResumeStore()
        h.advance(3000)
        run(h, "echo before")
        h.settle()
        let snapshot = try h.suspend(store: store)
        h.advance(8 * 86_400_000)
        XCTAssertTrue(h.server.exited, "MOSH_SERVER_NETWORK_TMOUT")
        try h.resume(snapshot, store: store)
        let restored = h.appScreen
        let took = h.advance(until: 60_000) { $0.finished }
        XCTAssertEqual(h.failure, .noAnswer)
        XCTAssertEqual(Double(took ?? 0), 15_000, accuracy: 100, "bounded by the contact timeout")
        XCTAssertEqual(h.appScreen, restored, "the screen shown meanwhile is the snapshot's, untouched")
        XCTAssertTrue(restored.contains("\nbefore"))
    }

    func testResumeAgainstAKilledServer() throws {
        let h = try SimHarness(link: .rtt(100), seed: 2)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        h.server.kill()
        try h.resume(snapshot, store: store, contactTimeout: 10_000)
        h.advance(until: 30_000) { $0.finished }
        XCTAssertEqual(h.failure, .noAnswer)
        XCTAssertGreaterThan(h.sentSequenceNumbers.count, 3, "it kept trying until the bound")
    }

    func testResumeAgainstAServerThatIsShuttingDown() throws {
        let h = try SimHarness(link: .rtt(100), seed: 2)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        h.advance(1000)
        h.server.terminate(now: h.now)   // SIGTERM, while it still has our address
        try h.resume(snapshot, store: store)
        let took = h.advance(until: 20_000) { $0.finished }
        XCTAssertEqual(h.failure, .sessionEnded)
        XCTAssertLessThan(took ?? .max, 1000, "the server's first answer says so")
        h.advance(500)
        XCTAssertTrue(h.server.exited, "our ack let it exit")
        XCTAssertFalse(h.resumed)
    }

    /// In the same process the app may keep its terminal: the restore output first resets
    /// it (screen, pen, modes, title), so what it shows is still exactly the held state.
    func testResumeIntoTheAppsExistingTerminal() throws {
        let h = try SimHarness(link: .rtt(200), seed: 14)
        let store = MemoryResumeStore()
        h.advance(3000)
        run(h, "vi")                     // leaves odd modes and a full screen behind
        h.advance(2000)
        h.type("ihello")
        h.advance(2000)
        let snapshot = try h.suspend(store: store)
        h.advance(1000)
        try h.resume(snapshot, store: store, keepTerminal: true)
        XCTAssertEqual(h.appScreen, h.mirrorScreen, "the reset leaves nothing of the old screen")
        settleResumed(h)
        h.type("\u{1b}")
        h.advance(500)
        run(h, ":q")
        h.advance(2000)
        run(h, "echo back")
        assertConverged(h)
    }

    func testResumeWithADifferentWindowSize() throws {
        let h = try SimHarness(link: .rtt(300), seed: 4)
        let store = MemoryResumeStore()
        h.advance(3000)
        run(h, "echo portrait")
        h.settle()
        let snapshot = try h.suspend(store: store)
        h.advance(5000)
        try h.resume(snapshot, store: store, cols: 60, rows: 30)   // the phone was rotated
        settleResumed(h)
        h.advance(3000)
        run(h, "echo landscape")
        assertConverged(h)
        XCTAssertEqual(h.client.remoteSize?.cols, 60)
        XCTAssertEqual(h.client.remoteSize?.rows, 30)
    }

    func testASnapshotIsSingleUseOnceTheSessionMovesOn() throws {
        let h = try SimHarness(link: .rtt(200), seed: 8)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        // A resume that never reaches the server (no network) and is killed: the snapshot
        // is still good.
        h.server.paused = true
        try h.resume(snapshot, store: store)
        h.advance(4000)
        h.kill()
        h.server.paused = false
        try h.resume(snapshot, store: store)
        settleResumed(h)
        // This one types: the session has moved on.
        run(h, "echo moved")
        h.advance(2000)
        h.kill()
        XCTAssertThrowsError(try h.resume(snapshot, store: store)) { error in
            XCTAssertEqual(error as? MoshResumeError, .snapshotStale)
        }
        XCTAssertEqual(h.server.prefixViolations, 0)
        XCTAssertEqual(Set(h.sentSequenceNumbers).count, h.sentSequenceNumbers.count)
    }

    func testAServerAtAStateWeNeverHadIsRejectedAtOnce() throws {
        // Only a broken store could get here (it lost a generation bump); the client must
        // still never show anything but a state it holds.
        let h = try SimHarness(link: .rtt(200), seed: 12)
        let store = MemoryResumeStore()
        h.advance(3000)
        let old = try h.suspend(store: store)
        let stale = try XCTUnwrap(store.secrets[old.sessionID])
        try h.resume(old, store: store)
        settleResumed(h)
        run(h, "echo newer")
        h.settle()
        h.kill()
        var forged = try XCTUnwrap(store.secrets[old.sessionID])
        forged.generation = stale.generation    // the bump "lost", the floors kept
        store.overwrite(forged)
        try h.resume(old, store: store)
        let restored = h.appScreen
        let took = h.advance(until: 20_000) { $0.finished }
        XCTAssertEqual(h.failure, .serverRejected)
        // At the server's first frame: it cannot apply our user state (its base is gone),
        // so that is its next heartbeat (3 s), long before the 15 s contact bound.
        XCTAssertLessThan(took ?? .max, 3000 + 400, "at the server's first answer, not after the contact bound")
        XCTAssertEqual(h.appScreen, restored, "nothing applied")
        XCTAssertEqual(h.server.prefixViolations, 0)
        XCTAssertEqual(h.server.numberReuses, 0)
    }

    /// The ordering guarantee, at the library's own boundary: once the snapshot exists the
    /// client emits no datagram, whatever reaches it (server frames, keys, timers, close,
    /// being dropped), so nothing newer than the snapshot can ever be acked or typed.
    func testASuspendedClientNeverSendsAgain() throws {
        let h = try SimHarness(link: .rtt(100), seed: 2)
        h.advance(3000)
        run(h, "echo hi")
        h.advance(30)   // frames on their way to the client
        let client = h.client
        let server = h.server
        _ = try client.suspend(now: h.now, hostname: "fake", endpoint: MoshEndpoint(host: "192.0.2.1", port: 60001),
                               serverPID: nil, takenAt: Date())
        var emitted: [Data] = []
        var t = h.now
        for _ in 0..<50 {
            t += 100
            for datagram in server.tick(now: t) { emitted += client.receive(datagram, now: t).datagrams }
            emitted += client.userInput(Data("x".utf8), now: t).datagrams
            emitted += client.service(now: t).datagrams
            emitted += client.networkPathChanged(now: t).datagrams
        }
        emitted += client.close(now: t).datagrams
        emitted += client.abandon(now: t)
        XCTAssertEqual(emitted.count, 0)
    }

    func testAResizeWaitsForTheServerSoAFailedResumeCanBeRetried() throws {
        let h = try SimHarness(link: .rtt(200), seed: 8)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        h.server.paused = true
        try h.resume(snapshot, store: store, cols: 50, rows: 30)   // rotated, no network
        h.advance(5000)
        h.kill()
        h.server.paused = false
        try h.resume(snapshot, store: store, cols: 50, rows: 30)
        settleResumed(h)
        h.advance(2000)
        assertConverged(h)
        XCTAssertEqual(h.client.remoteSize?.cols, 50)
    }

    /// A resume attempt that cannot reach the server still sends heartbeats, each a new
    /// user-state number, which the server may receive later. A retry from the same
    /// snapshot must not give its first keystroke one of those numbers: the server would
    /// ignore it as a state it already has, and the key would be lost.
    func testARetriedResumeNeverReusesAStateNumber() throws {
        let h = try SimHarness(link: .rtt(200), seed: 21)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        // Attempt one: the server is unreachable (its datagrams in flight still land).
        h.server.paused = true
        try h.resume(snapshot, store: store, contactTimeout: 60_000)
        h.advance(12_000)
        h.server.paused = false
        h.advance(80)   // its last heartbeats reach the server; then the process dies
        h.kill()
        try h.resume(snapshot, store: store)
        settleResumed(h)
        run(h, "echo kept")
        assertConverged(h)
        XCTAssertEqual(h.server.app.history, ["echo kept"], "no keystroke lost")
    }

    func testSuspendIsRefusedBeforeTheServerAnswers() throws {
        let h = try SimHarness(link: .rtt(2000), seed: 1)
        XCTAssertThrowsError(try h.suspend(store: MemoryResumeStore())) { error in
            guard case .notResumable? = error as? MoshResumeError else { return XCTFail("\(error)") }
        }
    }

    func testAFailedSaveLeavesNothingSent() throws {
        let h = try SimHarness(link: .rtt(200), seed: 1)
        let store = MemoryResumeStore()
        h.advance(3000)
        let snapshot = try h.suspend(store: store)
        store.dieAtSave = (store.saves + 1, false)
        let before = h.sentSequenceNumbers.count
        try h.resume(snapshot, store: store)
        h.advance(until: 5000) { $0.finished }
        XCTAssertEqual(h.sentSequenceNumbers.count, before, "the first datagram waits for the reservation")
        XCTAssertEqual(h.failure.map { if case .storeFailed = $0 { return true } else { return false } }, true)
    }

    // MARK: Nonces under arbitrary kills

    /// Random sessions where the process is killed at arbitrary instants (also inside a
    /// store write, before or after it is durable), suspended and resumed again and again.
    /// No sequence number may ever be sent twice with the key, and the server must never
    /// see a user state that breaks its rules.
    func testNoSequenceNumberIsEverReusedWhateverInstantTheProcessDies() throws {
        var totals = (kills: 0, suspends: 0, resumes: 0, refused: 0, storeDeaths: 0, datagrams: 0)
        for seed in UInt64(1)...80 {
            var rng = SeededRandom(seed: seed * 7919)
            let h = try SimHarness(link: .rtt(UInt64(40 + rng.below(500)), loss: Double(rng.below(15)) / 100), seed: seed)
            let store = MemoryResumeStore()
            var stored: MoshResumeSnapshot?   // the app's file
            var alive = true
            h.advance(2000)
            for _ in 0..<160 {
                if store.died {
                    // The process died inside a store write.
                    h.kill()
                    store.clearDeath()
                    alive = false
                    totals.storeDeaths += 1
                }
                if h.finished && alive { alive = false }   // a failed resume
                if !alive {
                    guard let snapshot = stored else { break }
                    h.advance(rng.below(5000))
                    if rng.chance(0.3) { store.dieAtSave = (store.saves + 1 + Int(rng.below(3)), rng.chance(0.5)) }
                    do {
                        try h.resume(snapshot, store: store, contactTimeout: 15_000)
                        totals.resumes += 1
                        alive = true
                    } catch MoshResumeError.snapshotStale {
                        totals.refused += 1   // the app would log in afresh
                        break
                    }
                    continue
                }
                switch rng.below(10) {
                case 0...4:
                    h.type(String(Array("abcdefgh ")[Int(rng.below(9))]))
                case 5:
                    h.type("\r")
                case 6:
                    if let snapshot = try? h.suspend(store: store) {
                        stored = snapshot
                        alive = false
                        totals.suspends += 1
                    }
                case 7:
                    h.kill()
                    alive = false
                    totals.kills += 1
                default:
                    break
                }
                h.advance(rng.below(rng.chance(0.2) ? 8000 : 400))
            }
            totals.datagrams += h.sentSequenceNumbers.count
            let seqs = h.sentSequenceNumbers
            XCTAssertEqual(Set(seqs).count, seqs.count, "seed \(seed): a sequence number was sent twice")
            XCTAssertEqual(h.server.prefixViolations, 0, "seed \(seed)")
            XCTAssertEqual(h.server.numberReuses, 0, "seed \(seed)")
        }
        print("[resume] arbitrary kills: \(totals)")
        XCTAssertGreaterThan(totals.resumes, 40)
        XCTAssertGreaterThan(totals.kills, 40)
        XCTAssertGreaterThan(totals.storeDeaths, 5)
    }

    // MARK: Size

    func testSnapshotSize() throws {
        var lines: [String] = []
        for (cols, rows) in [(80, 24), (200, 60)] {
            let h = try SimHarness(link: .rtt(100), seed: 1, cols: cols, rows: rows)
            let store = MemoryResumeStore()
            h.advance(3000)
            // Fill the screen with colourful, attribute-heavy text.
            h.type("colors \(rows)\r")
            h.settle()
            let snapshot = try h.suspend(store: store)
            let json = try JSONEncoder().encode(snapshot)
            let secret = try JSONEncoder().encode(store.secrets[snapshot.sessionID]!)
            lines.append("\(cols)x\(rows): snapshot \(json.count) bytes (state \(snapshot.state.count)), secret \(secret.count) bytes")
            XCTAssertLessThan(json.count, cols * rows * 4, "compact")
            XCTAssertLessThan(secret.count, 400)
        }
        print("[resume] snapshot size:\n" + lines.joined(separator: "\n"))
    }
}
