import Foundation
import SpliceTransport
import XCTest
@testable import SpliceMosh

/// Against a real mosh-server (1.4.0) on the host named by env vars. Skipped otherwise.
/// Remote commands are harmless (echo, stty, printf, exit); every server is started with
/// a short MOSH_SERVER_NETWORK_TMOUT so strays exit on their own.
final class MoshIntegrationTests: XCTestCase {
    func testEchoMarkerAppearsOnScreen() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let transport = try await server.connectMosh()
        let screen = HeadlessScreen.attach(transport.events)
        // The shell computes the marker, so seeing it proves the command ran (not just echo).
        try await transport.send(Data("echo splice-$((6*7))-ok\r".utf8))
        try await screen.waitForScreen(containing: "splice-42-ok")
        let stats = await transport.sessionStats
        XCTAssertGreaterThan(stats.diffsApplied, 0)
        XCTAssertEqual(stats.rejectedDatagrams, 0)
        await transport.close()
    }

    func testResizeIsHonoured() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let transport = try await server.connectMosh(size: TerminalSize(cols: 80, rows: 24))
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("stty size | sed 's/^/size-/'\r".utf8))
        try await screen.waitForScreen(containing: "size-24 80")

        await screen.resize(cols: 100, rows: 30)
        try await transport.resize(TerminalSize(cols: 100, rows: 30))
        try await transport.send(Data("stty size | sed 's/^/now-/'\r".utf8))
        try await screen.waitForScreen(containing: "now-30 100")
        let remote = await onTransportQueue(transport) { $0.remoteSize }
        XCTAssertEqual(remote?.cols, 100)
        XCTAssertEqual(remote?.rows, 30)
        await transport.close()
    }

    /// Mid-session the local UDP socket is torn down and a new one (new local port) takes
    /// over. Shell state set before the switch is still there after it: same session, no
    /// second bootstrap.
    func testRoamingToNewLocalPort() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let bootstraps = Counter()
        let transport = try await server.connectMosh(options: MoshTestServer.options(onBootstrap: { _ in bootstraps.increment() }))
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("ROAM=before-$((2+3)); echo set-$ROAM\r".utf8))
        try await screen.waitForScreen(containing: "set-before-5")
        let oldPort = await transport.localPort
        XCTAssertNotNil(oldPort)

        await transport.rebindForTesting()
        try await transport.send(Data("echo after-$ROAM-$((7*6))\r".utf8))
        try await screen.waitForScreen(containing: "after-before-5-42")
        let newPort = await transport.localPort
        XCTAssertNotNil(newPort)
        XCTAssertNotEqual(oldPort, newPort, "continued from a new local port")
        XCTAssertEqual(bootstraps.count, 1, "no reconnect or second bootstrap")
        await transport.close()
    }

    /// The server is told to give up after 8 s without hearing from us. 15 s of user
    /// silence later, typing still works: only the heartbeats kept it alive.
    func testSilenceIsBridgedByHeartbeats() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let transport = try await server.connectMosh(options: MoshTestServer.options(networkTimeout: 8))
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo quiet-$((1+1))\r".utf8))
        try await screen.waitForScreen(containing: "quiet-2")
        let before = await transport.sessionStats.heartbeatsSent

        try await Task.sleep(nanoseconds: 15_000_000_000)
        let finished = await screen.finished
        XCTAssertFalse(finished, "session must still be up after 15 s of silence")
        try await transport.send(Data("echo awake-$((3+4))\r".utf8))
        try await screen.waitForScreen(containing: "awake-7")
        let after = await transport.sessionStats.heartbeatsSent
        XCTAssertGreaterThanOrEqual(after - before, 4, "about one heartbeat every 3 s")
        await transport.close()
    }

    func testExitEndsWithSingleCleanClose() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let info = Box<MoshConnectInfo>()
        let transport = try await server.connectMosh(options: MoshTestServer.options(onBootstrap: { info.set($0) }))
        let pid = info.value?.serverPID
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo bye-$((2*2))\r".utf8))
        try await screen.waitForScreen(containing: "bye-4")
        try await transport.send(Data("exit\r".utf8))
        try await screen.waitForFinish(timeout: 15)
        let closes = await screen.closes
        XCTAssertEqual(closes.count, 1, "exactly one .closed")
        XCTAssertNil(closes.first ?? nil, "remote exit is a clean close")
        await assertThrowsClosed { try await transport.send(Data("x".utf8)) }
        await transport.close() // idempotent after a remote close

        if let pid { try await assertServerGone(server, pid: pid) }
    }

    func testCloseMakesServerGoAway() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let info = Box<MoshConnectInfo>()
        let transport = try await server.connectMosh(options: MoshTestServer.options(onBootstrap: { info.set($0) }))
        let pid = try XCTUnwrap(info.value?.serverPID, "server reported its pid")
        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo alive-$((5+5))\r".utf8))
        try await screen.waitForScreen(containing: "alive-10")
        let running = try await server.moshServerPIDs()
        XCTAssertTrue(running.contains(pid), "server \(pid) is running before close (running: \(running))")

        let started = Date()
        await transport.close()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 5, "shutdown was acknowledged, not timed out")
        await transport.close()
        await assertThrowsClosed { try await transport.send(Data("x".utf8)) }
        await assertThrowsClosed { try await transport.resize(TerminalSize(cols: 10, rows: 10)) }
        try await screen.waitForFinish()
        let closes = await screen.closes
        XCTAssertEqual(closes.count, 1)
        XCTAssertNil(closes.first ?? nil)
        try await assertServerGone(server, pid: pid)
    }

    // MARK: Helpers

    private func assertServerGone(_ server: MoshTestServer, pid: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        // Bounded: the server exits right after the shutdown handshake.
        let out = try await server.run("i=0; while kill -0 \(pid) 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; kill -0 \(pid) 2>/dev/null && echo STILL-RUNNING || echo GONE")
        XCTAssertTrue(out.contains("GONE"), "mosh-server \(pid) should have exited: \(out)", file: file, line: line)
    }

    private func onTransportQueue<T: Sendable>(_ transport: MoshTransport, _ body: @escaping @Sendable (MoshTransport) -> T) async -> T {
        await transport.inspect(body)
    }
}

func assertThrowsClosed(file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected TransportError.closed", file: file, line: line)
    } catch let error as TransportError {
        XCTAssertEqual(error, .closed, file: file, line: line)
    } catch {
        XCTFail("expected TransportError.closed, got \(error)", file: file, line: line)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { stored = value } }
    var value: T? { lock.withLock { stored } }
}
