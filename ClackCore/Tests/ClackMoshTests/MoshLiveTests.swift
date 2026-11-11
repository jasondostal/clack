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

    /// What the app would draw on row `row`: the screen, with the overlay over it when the
    /// overlay was made for exactly this screen (nil otherwise: the two streams are read
    /// at slightly different times, so a mismatch says nothing).
    private static func drawn(_ state: HeadlessScreenState, cursor: (x: Int, y: Int), fed: Int,
                              overlay: PredictionOverlay, row: Int) -> (text: String, cursor: Int?)? {
        let rows = state.text.split(separator: "\n", omittingEmptySubsequences: false)
        guard row < rows.count else { return nil }
        var chars = Array(rows[row]).map(String.init)
        if overlay.isEmpty { return (chars.joined(), cursor.y == row ? cursor.x : nil) }
        guard fed == overlay.afterOutput else { return nil }
        for cell in overlay.cells where cell.row == row && cell.col < chars.count { chars[cell.col] = cell.text }
        let c = overlay.cursor.map { ($0.col, $0.row) } ?? (cursor.x, cursor.y)
        return (chars.joined(), c.1 == row ? c.0 : nil)
    }

    /// Each key counts as predicted when the app would have drawn it before the server's
    /// echo of it arrived (a poller watches the screen and the overlay every few ms, so
    /// the verdict does not depend on how fast this test's own loop is scheduled).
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
            let text = Array("echo_hello_world_typed_fast_and_then_some_more")
            let (startX, startY) = await screen.cursor
            let firstDrawn = LatencyBox.Marks(count: text.count), firstEchoed = LatencyBox.Marks(count: text.count)
            let typedAt = LatencyBox.Marks(count: text.count)
            let poller = Task {
                while !Task.isCancelled {
                    let state = await screen.state, cursor = await screen.cursor, fed = await screen.outputCount
                    let overlay = await overlays.latest
                    let rows = state.text.split(separator: "\n", omittingEmptySubsequences: false)
                    let truth = startY < rows.count ? Array(rows[startY]) : []
                    let shown = Self.drawn(state, cursor: cursor, fed: fed, overlay: overlay, row: startY).map { Array($0.text) }
                    for i in 0..<text.count where typedAt.get(i) != nil {
                        let col = startX + i
                        if truth.count > col, truth[col] == text[i] { firstEchoed.mark(i) }
                        if let shown, shown.count > col, shown[col] == text[i], !overlay.isEmpty { firstDrawn.mark(i) }
                    }
                    try? await Task.sleep(nanoseconds: 3_000_000)
                }
            }
            for (i, ch) in text.enumerated() {
                typedAt.mark(i)
                try await transport.send(Data(String(ch).utf8))
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try await screen.wait(for: "every echo", timeout: 30) { state in
                let rows = state.text.split(separator: "\n", omittingEmptySubsequences: false)
                return startY < rows.count && String(rows[startY]).contains(String(text))
            }
            try await Task.sleep(nanoseconds: UInt64(rtt) * 3_000_000)
            poller.cancel()
            let final = await overlays.latest
            XCTAssertTrue(final.isEmpty, "RTT \(rtt): overlay empty after quiescence: \(final)")
            let predicted = (0..<text.count).map { i -> Bool in
                guard let d = firstDrawn.get(i) else { return false }
                return firstEchoed.get(i).map { d < $0 } ?? true
            }
            let first = predicted.firstIndex(of: true) ?? text.count
            XCTAssertTrue(predicted[first...].allSatisfy { $0 }, "RTT \(rtt): once predictions show, every key is drawn before its echo: \(predicted)")
            // The protocol's floor (see PredictionRecoveryTests), plus one lost frame's
            // retransmission (RTO, at most 1 s) when the link loses packets.
            let frame = min(max(rtt / 2, 20), 250)
            let bound = (rtt + 2 * frame + (loss > 0 ? 1000 : 0) + 300) / 100 + 1
            XCTAssertLessThanOrEqual(first, bound, "RTT \(rtt): confidence comes after about one round trip: \(predicted)")
            // And from then on typing is instant: drawn well within the 100 ms between keys.
            let instant = (0..<text.count).map { i in
                firstDrawn.get(i).flatMap { d in typedAt.get(i).map { d - $0 < 0.1 } } ?? false
            }
            XCTAssertTrue(instant[min(bound, text.count)...].allSatisfy { $0 }, "RTT \(rtt): instant from key \(bound) on: \(instant)")
            let echoes = (0..<text.count).compactMap { i in firstEchoed.get(i).flatMap { e in typedAt.get(i).map { (e - $0) * 1000 } } }.sorted()
            let truthMedian = echoes.isEmpty ? 0 : echoes[echoes.count / 2]
            XCTAssertGreaterThanOrEqual(truthMedian, Double(rtt) * 0.9, "the server's echo takes the RTT")
            let firstInstant = instant.lastIndex(of: false).map { $0 + 1 } ?? 0
            table.append(String(format: "RTT %4d loss %2.0f%%: %2d of %d keys drawn before their echo (from key %d on), instant from key %d on; server echo median %4.0f ms",
                                rtt, loss * 100, predicted.filter { $0 }.count, text.count, first, firstInstant, truthMedian))
            await transport.close()
        }
        print("[prediction live] real mosh-server behind the latency shim:\n" + table.joined(separator: "\n"))
    }

    /// bash's readline on the real server, editing the middle of a line: every key after
    /// confidence is drawn before its echo, and nothing drawn is ever anything but a state
    /// the line really passes through.
    func testMidLineEditingInBashAtSimulatedLatency() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let left = "\u{1b}OD", right = "\u{1b}OC", backspace = "\u{7f}"
        var table: [String] = []
        for (rtt, loss) in [(200, 0.0), (500, 0.05)] {
            let (transport, _) = try await connect(server, command: "PS1='$ ' INPUTRC=/dev/null exec bash --norc --noprofile -i") {
                $0.linkFactory = ImpairedLink.factory(LinkProfile(oneWay: UInt64(rtt / 2), lossUp: loss, lossDown: loss), seed: UInt64(rtt) + 7)
            }
            let screen = HeadlessScreen.attach(transport.events)
            let overlays = OverlayWatcher.attach(transport.predictions)
            try await screen.waitForScreen(containing: "$ ")
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let (_, row) = await screen.cursor
            // (No key returns the line to a state it had before, so "drawn before its echo"
            // is unambiguous.)
            let keys = "echo hello world".map(String.init) + Array(repeating: left, count: 5) + "big ".map(String.init)
                + [left, left, left, backspace, right, right, right, "é", "X", left, backspace, "Z"]
            // readline's line after each key, and where the cursor is.
            var line: [Character] = [], pos = 0
            var states: [(text: String, cursor: Int)] = [("$ ", 2)]
            for key in keys {
                switch key {
                case left: pos -= 1
                case right: pos += 1
                case backspace: line.remove(at: pos - 1); pos -= 1
                default: line.insert(Character(key), at: pos); pos += 1
                }
                states.append(("$ " + String(line), 2 + pos))
            }
            func pad(_ s: String) -> String { s + String(repeating: " ", count: max(0, 80 - s.count)) }
            let typed = LatencyBox.Marks(count: keys.count), drawnFirst = LatencyBox.Marks(count: keys.count)
            let echoedFirst = LatencyBox.Marks(count: keys.count)
            let wrong = LatencyBox()
            let poller = Task {
                // How far through `states` the screen has got (states can repeat, e.g. a
                // backspace right after a typed space, so it advances in order).
                var progress = 0
                while !Task.isCancelled {
                    let state = await screen.state, cursor = await screen.cursor, fed = await screen.outputCount
                    let overlay = await overlays.latest
                    let n = (0..<keys.count).filter { typed.get($0) != nil }.count
                    if let shown = Self.drawn(state, cursor: cursor, fed: fed, overlay: overlay, row: row) {
                        let truthRow = state.text.split(separator: "\n", omittingEmptySubsequences: false)[row]
                        let truthState = (String(truthRow), cursor.y == row ? cursor.x : -1)
                        if !overlay.isEmpty, !states[0...n].contains(where: { pad($0.text) == shown.text && $0.cursor == shown.cursor }) {
                            wrong.add(1)
                            print("[mid-line live] drawn \(shown) is no state of the line after \(n) keys")
                        }
                        for i in 0..<n {
                            let want = states[i + 1]
                            if pad(want.text) == shown.text && want.cursor == shown.cursor && !overlay.isEmpty { drawnFirst.mark(i) }
                        }
                        if progress < n, let k = ((progress + 1)...n).first(where: {
                            pad(states[$0].text) == truthState.0 && states[$0].cursor == truthState.1
                        }) {
                            for i in progress..<k { echoedFirst.mark(i) }
                            progress = k
                        }
                    }
                    try? await Task.sleep(nanoseconds: 3_000_000)
                }
            }
            for (i, key) in keys.enumerated() {
                typed.mark(i)
                try await transport.send(Data(key.utf8))
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            let final = pad(states.last!.text)
            try await screen.wait(for: "the edited line", timeout: 20) { state in
                state.text.split(separator: "\n", omittingEmptySubsequences: false)[row] == final
            }
            try await Task.sleep(nanoseconds: UInt64(rtt) * 3_000_000)
            poller.cancel()
            let overlay = await overlays.latest
            XCTAssertTrue(overlay.isEmpty, "RTT \(rtt): \(overlay)")
            XCTAssertEqual(wrong.values.count, 0, "RTT \(rtt): nothing drawn but states the line passes through")
            let predicted = (0..<keys.count).map { i -> Bool in
                guard let d = drawnFirst.get(i) else { return false }
                return echoedFirst.get(i).map { d < $0 } ?? true
            }
            let verdicts = await transport.inspect { $0.client.predictor.stats }
            print("[mid-line live] RTT \(rtt): predicted \(predicted.map { $0 ? 1 : 0 }) confirmed \(verdicts.confirmed) wrong \(verdicts.wrong) demoted \(verdicts.demoted)")
            let editing = Array(predicted[16...])
            XCTAssertEqual(editing, Array(repeating: true, count: editing.count),
                           "RTT \(rtt): every mid-line key drawn before its echo: \(predicted)")
            table.append("RTT \(rtt) loss \(Int(loss * 100))%: \(predicted.filter { $0 }.count) of \(keys.count) keys drawn before their echo, \(editing.filter { $0 }.count) of \(editing.count) mid-line")
            try await transport.send(Data("\u{15}exit\r".utf8))
            await transport.close()
        }
        print("[mid-line live] bash on the real server behind the latency shim:\n" + table.joined(separator: "\n"))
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

    /// The first time each of `count` things happened (seconds, monotonic).
    final class Marks: @unchecked Sendable {
        private let lock = NSLock()
        private var at: [Double?]
        init(count: Int) { at = Array(repeating: nil, count: count) }
        func mark(_ i: Int) {
            let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            lock.withLock { if at[i] == nil { at[i] = now } }
        }
        func get(_ i: Int) -> Double? { lock.withLock { at[i] } }
    }
}
