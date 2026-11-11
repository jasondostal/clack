import Foundation
import ClackTransport
import XCTest
@testable import ClackMosh

/// Against a real mosh-server (1.4.0) on the host named by env vars; skipped otherwise.
/// Remote commands are harmless (echo, cat, read, kill -STOP/-CONT of our own
/// mosh-server); every server has a short MOSH_SERVER_NETWORK_TMOUT, and every test
/// that stops a server resumes it on all paths.
final class MoshLiveTests: XCTestCase {
    private static func isStalled(_ c: Connectivity) -> Bool { if case .stalled = c { return true } else { return false } }
    private static func isLive(_ c: Connectivity) -> Bool { c == .live }

    private func connect(_ server: MoshTestServer, command: String? = nil, timeout: Int = 60,
                         configure: (inout MoshTransport.ConnectOptions) -> Void = { _ in }) async throws -> (MoshTransport, MoshConnectInfo) {
        let info = Box<MoshConnectInfo>()
        var options = MoshTestServer.options(networkTimeout: timeout, onBootstrap: { info.set($0) })
        configure(&options)
        let transport = try await server.connectMosh(command: command, options: options)
        return (transport, try XCTUnwrap(info.value))
    }

    /// Runs `body` with our mosh-server stopped (SIGSTOP), and always resumes it.
    private func whileStopped<T>(_ server: MoshTestServer, pid: Int, _ body: () async throws -> T) async throws -> T {
        let out = try await server.run("kill -STOP \(pid) && echo STOPPED")
        XCTAssertTrue(out.contains("STOPPED"), out)
        do {
            let result = try await body()
            _ = try await server.run("kill -CONT \(pid); echo RESUMED")
            return result
        } catch {
            _ = try? await server.run("kill -CONT \(pid); echo RESUMED")
            throw error
        }
    }

    private func assertServerGone(_ server: MoshTestServer, pid: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let out = try await server.run("i=0; while kill -0 \(pid) 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; kill -0 \(pid) 2>/dev/null && { kill \(pid); echo STILL-RUNNING; } || echo GONE")
        XCTAssertTrue(out.contains("GONE"), "mosh-server \(pid) should have exited: \(out)", file: file, line: line)
    }

    // MARK: Connectivity (item 1)

    func testStalledWhileServerIsStoppedThenLiveAgain() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (transport, info) = try await connect(server)
        let pid = try XCTUnwrap(info.serverPID)
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo before-$((1+2))\r".utf8))
        try await screen.waitForScreen(containing: "before-3")

        var stoppedAt = Date()
        try await whileStopped(server, pid: pid) {
            stoppedAt = Date()
            try await screen.waitForConnectivity(Self.isStalled, timeout: 15)
        }
        try await screen.waitForConnectivity(Self.isLive, timeout: 15)
        try await transport.send(Data("echo after-$((2+3))\r".utf8))
        try await screen.waitForScreen(containing: "after-5")

        let events = await screen.connectivity
        XCTAssertEqual(events.count, 2, "exactly .stalled then .live: \(events)")
        guard events.count == 2, case .stalled(let since) = events[0].change else { return XCTFail("\(events)") }
        XCTAssertEqual(events[1].change, .live)
        // The server's heartbeats come every 3 s, so the last contact is at most ~3 s
        // before the stop (plus the SSH round trip that delivered the signal).
        XCTAssertLessThanOrEqual(since.timeIntervalSince(stoppedAt), 0.5)
        XCTAssertGreaterThan(since.timeIntervalSince(stoppedAt), -4.5)
        let reported = events[0].at.timeIntervalSince(since)
        XCTAssertEqual(reported, 6.5, accuracy: 1.0, "stalled about 6.5 s after the last contact")

        await transport.close()
        try await screen.waitForFinish()
        let after = await screen.eventsAfterClose
        XCTAssertEqual(after, 0, "nothing after .closed")
        try await assertServerGone(server, pid: pid)
    }

    // MARK: Closing (item 5)

    func testCloseIsImmediateWhileStalledAndTheServerStillGoesAway() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (transport, info) = try await connect(server)
        let pid = try XCTUnwrap(info.serverPID)
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo up-$((4+4))\r".utf8))
        try await screen.waitForScreen(containing: "up-8")
        let took = try await whileStopped(server, pid: pid) { () -> Double in
            try await screen.waitForConnectivity(Self.isStalled, timeout: 15)
            let started = Date()
            await transport.close()
            return Date().timeIntervalSince(started)
        }
        XCTAssertLessThan(took, 0.5, "close() does not wait for a server that is not answering")
        // Resumed, the server reads our one shutdown datagram, acks it and exits.
        try await assertServerGone(server, pid: pid)
    }

    func testDroppedTransportShutsTheServerDown() async throws {
        let server = try MoshTestServer.fromEnvironment()
        var (transport, info): (MoshTransport?, MoshConnectInfo) = try await connect(server, timeout: 600)
        let pid = try XCTUnwrap(info.serverPID)
        let screen = HeadlessScreen.attach(transport!.events)
        try await transport!.send(Data("echo alive-$((9+1))\r".utf8))
        try await screen.waitForScreen(containing: "alive-10")
        weak var weakTransport = transport
        transport = nil
        XCTAssertNil(weakTransport, "nothing else keeps the transport alive")
        try await screen.waitForFinish()
        // MOSH_SERVER_NETWORK_TMOUT is 600 s here: only our shutdown can make it exit now.
        try await assertServerGone(server, pid: pid)
    }

    // MARK: Roaming and addressing (item 2)

    func testPathChangeMovesToAFreshSocketAndTheOldOneStillDelivers() async throws {
        let server = try MoshTestServer.fromEnvironment()
        // A 300 ms RTT so the server's replies are still on their way to the old port
        // when we switch.
        let (transport, info) = try await connect(server) { $0.linkFactory = ImpairedLink.factory(LinkProfile(oneWay: 150)) }
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("ROAM=kept; echo set-$ROAM\r".utf8))
        try await screen.waitForScreen(containing: "set-kept")
        let oldPort = await transport.localPort
        try await transport.send(Data("echo inflight-$((6*7))\r".utf8))
        try await Task.sleep(nanoseconds: 200_000_000) // request delivered, reply under way
        let started = Date()
        await transport.simulatePathChangeForTesting()
        try await screen.waitForScreen(containing: "inflight-42", timeout: 5)
        let waited = Date().timeIntervalSince(started)
        try await transport.send(Data("echo after-$ROAM-$((3*3))\r".utf8))
        try await screen.waitForScreen(containing: "after-kept-9")
        let newPort = await transport.localPort
        XCTAssertNotNil(newPort)
        XCTAssertNotEqual(newPort, oldPort, "a fresh socket")
        let retired = await transport.inspect { $0.retiredLinkCount }
        XCTAssertEqual(retired, 1, "the old socket is kept for a while")
        let onOld = await transport.inspect { $0.datagramsOnRetiredLinks }
        XCTAssertGreaterThan(onOld, 0, "replies already sent to the old port were received there")
        XCTAssertLessThan(waited, 1.0, "no retransmission wait after the switch")
        for _ in 0..<3 { await transport.roam() }
        let retiredAfter = await transport.inspect { $0.retiredLinkCount }
        XCTAssertLessThanOrEqual(retiredAfter, MoshTransport.maxRetiredLinks)
        try await transport.send(Data("echo still-$ROAM\r".utf8))
        try await screen.waitForScreen(containing: "still-kept")
        XCTAssertEqual(info.port, transport.connectInfo.port)
        await transport.close()
    }

    func testUDPGoesToTheAddressTheSSHLoginReached() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (transport, info) = try await connect(server)
        let peer = try XCTUnwrap(info.peerAddress, "the bootstrap learned the address from SSH_CONNECTION")
        let expected = PeerAddress.canonical(server.host)
        if let expected {
            XCTAssertEqual(peer, expected)
        } else {
            let resolved = await PeerAddress.resolve(server.host)
            XCTAssertTrue(resolved.compactMap(PeerAddress.canonical).contains(peer), "\(peer) in \(resolved)")
        }
        let endpoint = await transport.inspect { $0.peerEndpoint }
        XCTAssertEqual(endpoint.host, peer, "an IP literal, not the hostname")
        let budget = await transport.inspect { $0.client.session.datagramBudget }
        XCTAssertEqual(budget, endpoint.family == .ipv4 ? 1252 : 1216)
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo peer-$((1+1))\r".utf8))
        try await screen.waitForScreen(containing: "peer-2")
        await transport.close()
    }

    func testServerPortRange() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (transport, info) = try await connect(server) { $0.server.udpPorts = 60600...60650 }
        XCTAssertTrue((60600...60650).contains(info.port), "\(info.port)")
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo ranged-$((5*5))\r".utf8))
        try await screen.waitForScreen(containing: "ranged-25")
        await transport.close()
    }

    // MARK: Held states under loss and reordering (item 3)

    struct LiveTyping {
        var latencies: [Double] = []
        var skipped = 0
        var appliedToOlder = 0
        var repairMismatches = 0
        func percentile(_ p: Double) -> Double {
            let s = latencies.sorted()
            return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))]
        }
        func stalls(over limit: Double) -> Int { latencies.filter { $0 > limit }.count }
    }

    private func liveTyping(_ server: MoshTestServer, profile: LinkProfile, hold: Bool, seed: UInt64) async throws -> LiveTyping {
        let (transport, _) = try await connect(server, command: "stty -icanon -echo; cat") {
            $0.linkFactory = ImpairedLink.factory(profile, seed: seed)
            $0.holdOlderStates = hold
            $0.predictionDisplay = .never
        }
        let screen = HeadlessScreen.attach(transport.events)
        try await Task.sleep(nanoseconds: 1_500_000_000) // SRTT settles
        let line = Array("abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUV")
        let results = LatencyBox()
        var waits: [Task<Void, Never>] = []
        for i in 0..<line.count {
            let expected = String(line[0...i])
            let started = Date()
            try await transport.send(Data(String(line[i]).utf8))
            waits.append(Task {
                do {
                    try await screen.wait(for: "echo \(i)", timeout: 20) { $0.text.contains(expected) }
                    results.add(Date().timeIntervalSince(started) * 1000)
                } catch {
                    results.add(20_000)
                }
            })
            try await Task.sleep(nanoseconds: 70_000_000)
        }
        for wait in waits { await wait.value }
        var result = LiveTyping()
        result.latencies = results.values
        let stats = await transport.sessionStats
        result.skipped = stats.diffsSkippedOldState
        result.appliedToOlder = stats.diffsAppliedToOlderState
        result.repairMismatches = await transport.inspect { $0.client.screens.stats.repairMismatches }
        await transport.close()
        return result
    }

    func testHeldStatesAgainstRealServerUnderLossAndReordering() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let rtt = 200.0
        let profiles: [(String, LinkProfile)] = [
            ("clean", LinkProfile(oneWay: 100)),
            ("5% loss", LinkProfile(oneWay: 100, lossUp: 0.05, lossDown: 0.05)),
            ("20% loss", LinkProfile(oneWay: 100, lossUp: 0.2, lossDown: 0.2)),
            ("reorder", LinkProfile(oneWay: 100, reorder: 0.25, reorderExtra: 60)),
        ]
        var lines: [String] = []
        var allSingle: [Double] = [], allHeld: [Double] = [], skippedSingle = 0, skippedHeld = 0
        for (index, (name, profile)) in profiles.enumerated() {
            let single = try await liveTyping(server, profile: profile, hold: false, seed: UInt64(index + 1))
            let held = try await liveTyping(server, profile: profile, hold: true, seed: UInt64(index + 1))
            XCTAssertEqual(held.repairMismatches, 0)
            XCTAssertTrue(single.latencies.allSatisfy { $0 < 20_000 } && held.latencies.allSatisfy { $0 < 20_000 }, "\(name): every key echoed")
            allSingle += single.latencies; allHeld += held.latencies
            skippedSingle += single.skipped; skippedHeld += held.skipped
            func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(max(v.count, 1)) }
            lines.append(String(format: "%-9@ single: mean %4.0f p50 %4.0f p90 %4.0f max %5.0f skipped %3d | held: mean %4.0f p50 %4.0f p90 %4.0f max %5.0f skipped %3d older-base %3d",
                                name as NSString, mean(single.latencies), single.percentile(0.5), single.percentile(0.9), single.latencies.max() ?? 0,
                                single.skipped, mean(held.latencies), held.percentile(0.5), held.percentile(0.9),
                                held.latencies.max() ?? 0, held.skipped, held.appliedToOlder))
        }
        print("[hold-states live] real mosh-server, shim RTT \(Int(rtt)) ms, 58 keys at 70 ms, keystroke -> echo ms:\n" + lines.joined(separator: "\n"))
        XCTAssertLessThan(skippedHeld, skippedSingle, "fewer diffs wasted")
        // Single live runs are noisy (scheduling on a shared Mac); compare over all profiles.
        let meanSingle = allSingle.reduce(0, +) / Double(allSingle.count), meanHeld = allHeld.reduce(0, +) / Double(allHeld.count)
        XCTAssertLessThan(meanHeld, meanSingle, "lower echo latency overall")
    }

    // MARK: Prediction against the real server (item 4)

    func testPredictionAtSimulatedLatency() async throws {
        let server = try MoshTestServer.fromEnvironment()
        var table: [String] = []
        for (rtt, loss) in [(200, 0.0), (500, 0.05), (1000, 0.05)] {
            let (transport, _) = try await connect(server, command: "stty -icanon -echo; cat") {
                $0.linkFactory = ImpairedLink.factory(LinkProfile(oneWay: UInt64(rtt / 2), lossUp: loss, lossDown: loss), seed: UInt64(rtt))
            }
            let screen = HeadlessScreen.attach(transport.events)
            let overlays = OverlayWatcher.attach(transport.predictions)
            try await Task.sleep(nanoseconds: 3_000_000_000) // SRTT settles above the display threshold
            let text = Array("echo_hello_world_typed_fast")
            let (startX, startY) = await screen.cursor
            func rowChars(_ state: HeadlessScreenState) -> [Character] {
                let rows = state.text.split(separator: "\n", omittingEmptySubsequences: false)
                return startY < rows.count ? Array(rows[startY]) : []
            }
            var visible: [Double] = []
            let truth = LatencyBox()
            var truthWaits: [Task<Void, Never>] = []
            for (i, ch) in text.enumerated() {
                let started = Date()
                try await transport.send(Data(String(ch).utf8))
                let col = startX + i
                truthWaits.append(Task {
                    do {
                        try await screen.wait(for: "echo \(i)", timeout: 20) { state in
                            let row = state.text.split(separator: "\n", omittingEmptySubsequences: false)
                            guard startY < row.count else { return false }
                            let chars = Array(row[startY])
                            return chars.count > col && chars[col] == ch
                        }
                        truth.add(Date().timeIntervalSince(started) * 1000)
                    } catch { truth.add(20_000) }
                })
                // Poll for up to 100 ms (the typing cadence) for the key to be visible.
                var seenVisible: Double?
                while seenVisible == nil {
                    let chars = rowChars(await screen.state)
                    let overlay = await overlays.latest
                    let fed = await screen.outputCount
                    let predicted = fed >= overlay.afterOutput
                        && overlay.cells.contains { $0.row == startY && $0.col == col && $0.text == String(ch) }
                    let echoed = chars.count > col && chars[col] == ch
                    let elapsed = Date().timeIntervalSince(started) * 1000
                    if predicted || echoed { seenVisible = elapsed }
                    if elapsed > 100 { break }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                visible.append(seenVisible ?? -1)
                let rest = 100 - Date().timeIntervalSince(started) * 1000
                if rest > 0 { try await Task.sleep(nanoseconds: UInt64(rest * 1_000_000)) }
            }
            for wait in truthWaits { await wait.value }
            try await Task.sleep(nanoseconds: UInt64(rtt) * 3_000_000)
            let final = await overlays.latest
            XCTAssertTrue(final.isEmpty, "RTT \(rtt): overlay empty after quiescence: \(final)")
            let line = String(rowChars(await screen.state))
            XCTAssertTrue(line.contains(String(text)), line)
            let instant = visible.filter { $0 >= 0 && $0 < 20 }.count
            XCTAssertGreaterThanOrEqual(instant, text.count / 2, "RTT \(rtt): most keys visible at once: \(visible)")
            let truthSorted = truth.values.sorted()
            let truthMedian = truthSorted[truthSorted.count / 2]
            XCTAssertGreaterThanOrEqual(truthMedian, Double(rtt) * 0.9, "the server's echo takes the RTT")
            table.append(String(format: "RTT %4d loss %2.0f%%: %2d of %d keys visible within 20 ms of typing (first ones wait for confidence); server echo median %4.0f ms; visible ms %@",
                                rtt, loss * 100, instant, text.count, truthMedian, visible.map { $0 < 0 ? ">100" : String(Int($0)) }.joined(separator: " ")))
            await transport.close()
        }
        print("[prediction live] real mosh-server behind the latency shim:\n" + table.joined(separator: "\n"))
    }

    func testNoPredictionShownForEchoOffInputOnRealServer() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let script = "printf 'name: '; read n; printf 'pw: '; stty -echo; read p; stty echo; printf '\\nhi %s %s\\n' \"$n\" \"${#p}\"; sleep 30"
        let (transport, _) = try await connect(server, command: script) {
            $0.linkFactory = ImpairedLink.factory(LinkProfile(oneWay: 250))
        }
        let screen = HeadlessScreen.attach(transport.events)
        let overlays = OverlayWatcher.attach(transport.predictions)
        try await screen.waitForScreen(containing: "name:")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        for ch in "bobby" {
            try await transport.send(Data(String(ch).utf8))
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        let shownForName = await overlays.everShown
        XCTAssertTrue(shownForName, "echoed input is predicted")
        try await screen.waitForScreen(containing: "name: bobby")
        try await transport.send(Data("\r".utf8))
        try await screen.waitForScreen(containing: "pw:")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await overlays.startRecording()
        for ch in "s3cret!" {
            try await transport.send(Data(String(ch).utf8))
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let shownForPassword = await overlays.shownLog
        XCTAssertEqual(shownForPassword, [], "nothing shown at the echo-off prompt")
        try await transport.send(Data("\r".utf8))
        try await screen.waitForScreen(containing: "hi bobby 7")
        let text = await screen.state.text
        XCTAssertFalse(text.contains("s3cret"))
        await transport.close()
    }
}

final class LatencyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ v: Double) { lock.withLock { stored.append(v) } }
    var values: [Double] { lock.withLock { stored } }
}
