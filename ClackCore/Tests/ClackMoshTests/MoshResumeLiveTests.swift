import Foundation
import ClackTransport
import XCTest
@testable import ClackMosh

/// Resuming against the real mosh-server (1.4.0) on the host named by env vars; skipped
/// otherwise. The session runs bash inside tmux on its own socket (never the default one),
/// so the server's screen can be read cell for cell over plain SSH (`capture-pane`).
/// Every server started here has a short MOSH_SERVER_NETWORK_TMOUT and is ended or killed
/// by pid at the end; the tmux server on our socket is killed too.
final class MoshResumeLiveTests: XCTestCase {
    static let socket = "clackresume\(UInt32.random(in: 0...99999))"

    private func connect(_ server: MoshTestServer, timeout: Int = 180) async throws -> (MoshTransport, MoshConnectInfo) {
        let info = Box<MoshConnectInfo>()
        let options = MoshTestServer.options(networkTimeout: timeout, onBootstrap: { info.set($0) })
        let command = "exec tmux -L \(Self.socket) -f /dev/null new-session -s r 'PS1=\"$ \" INPUTRC=/dev/null exec bash --norc --noprofile -i' \\; set-option -g status off"
        let transport = try await server.connectMosh(command: command, options: options)
        return (transport, try XCTUnwrap(info.value))
    }

    /// The tmux pane's text, row by row (trailing blanks dropped), and its cursor.
    private func truth(_ server: MoshTestServer) async throws -> (rows: [String], cursor: (x: Int, y: Int)) {
        let out = try await server.run("tmux -L \(Self.socket) capture-pane -p -t r; echo CURSOR $(tmux -L \(Self.socket) display -p -t r '#{cursor_x} #{cursor_y}')")
        var lines = out.components(separatedBy: "\r\n")
        guard let at = lines.lastIndex(where: { $0.hasPrefix("CURSOR ") }) else { throw TimedOut(what: "capture", screen: out) }
        let fields = lines[at].split(separator: " ")
        lines = Array(lines[..<at])
        return (lines.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) },
                (Int(fields[1]) ?? -1, Int(fields[2]) ?? -1))
    }

    private func assertSameScreen(_ screen: HeadlessScreen, _ server: MoshTestServer, _ what: String,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        try await screen.settle(quiet: 1.0, timeout: 15)
        let (rows, cursor) = try await truth(server)
        let ours = await screen.state.text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        let n = max(rows.count, ours.count)
        for i in 0..<n {
            let a = i < ours.count ? ours[i] : "", b = i < rows.count ? rows[i] : ""
            XCTAssertEqual(a, b, "\(what): row \(i)", file: file, line: line)
        }
        let c = await screen.cursor
        XCTAssertEqual(c.x, cursor.x, "\(what): cursor column", file: file, line: line)
        XCTAssertEqual(c.y, cursor.y, "\(what): cursor row", file: file, line: line)
    }

    private func type(_ transport: MoshTransport, _ text: String) async throws {
        for ch in text {
            try await transport.send(Data(String(ch).utf8))
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func cleanup(_ server: MoshTestServer, pid: Int?) async {
        var command = "tmux -L \(Self.socket) kill-server 2>/dev/null; rm -f /tmp/tmux-$(id -u)/\(Self.socket); "
        if let pid { command += "kill \(pid) 2>/dev/null; " }
        _ = try? await server.run(command + "echo CLEANED")
    }

    func testResumeAfterTheAppIsKilled() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (first, info) = try await connect(server)
        let pid = info.serverPID
        let store = MemoryResumeStore()
        do {
            let screen1 = HeadlessScreen.attach(first.events)
            try await screen1.waitForScreen(containing: "$ ")
            try await type(first, "X=resume-$((6*7)); echo set-$X\r")
            try await screen1.waitForScreen(containing: "set-resume-42")
            // Something that prints while we are away.
            try await type(first, "(sleep 8; echo bg-done-$X) &\r")
            try await type(first, "echo typed-but-maybe-unacked")
            let snapshot = try await first.suspend(store: store)
            try await screen1.waitForFinish(timeout: 5)
            // The process is gone: no shutdown went out, the server lives on.
            let alive = try await server.run("kill -0 \(pid ?? 0) && echo ALIVE")
            XCTAssertTrue(alive.contains("ALIVE"), alive)

            // Long enough for the server to detach (40 s) and the background job to print.
            try await Task.sleep(nanoseconds: 45_000_000_000)

            let second = try await MoshTransport.resume(snapshot: snapshot, size: TerminalSize(cols: 80, rows: 24), store: store)
            let screen2 = HeadlessScreen.attach(second.events)
            try await screen2.waitForScreen(containing: "bg-done-resume-42", timeout: 20)
            try await assertSameScreen(screen2, server, "after resume")
            try await type(second, "\r")
            try await screen2.waitForScreen(containing: "\ntyped-but-maybe-unacked")
            // A full-screen program, then suspend in the middle of it.
            try await type(second, "vi -u NONE\r")
            try await screen2.waitForScreen(containing: "~")
            try await type(second, "ihello from before")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let snapshot2 = try await second.suspend(store: store)
            try await Task.sleep(nanoseconds: 3_000_000_000)

            // The phone was rotated meanwhile.
            let third = try await MoshTransport.resume(snapshot: snapshot2, size: TerminalSize(cols: 100, rows: 30), store: store)
            let screen3 = HeadlessScreen.attach(third.events, cols: 100, rows: 30)
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try await type(third, " and after\u{1b}")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try await assertSameScreen(screen3, server, "vi after a rotated resume")
            let text = await screen3.state.text
            XCTAssertTrue(text.contains("hello from before and after"), text)
            try await type(third, ":q!\r")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try await type(third, "echo still-$X\r")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let last = await screen3.state.text
            XCTAssertTrue(last.contains("still-resume-42"), "the shell's state survived: \(last)")
            let stats = await third.sessionStats
            XCTAssertEqual(stats.diffsSkippedOldState, 0)
            await third.close()

            // The first snapshot moved on: refused.
            do {
                _ = try await MoshTransport.resume(snapshot: snapshot, size: TerminalSize(cols: 80, rows: 24), store: store)
                XCTFail("a stale snapshot was accepted")
            } catch let error as MoshResumeError {
                XCTAssertEqual(error, .snapshotStale)
            }
        } catch {
            await cleanup(server, pid: pid)
            throw error
        }
        await cleanup(server, pid: pid)
    }

    /// SIGKILL: the process is just gone. SIGTERM: mosh-server shuts the session down and
    /// tells whoever asks.
    func testResumeAfterTheServerWasKilledFailsClearly() async throws {
        try await resumeAfterKill(signal: "KILL", expect: .noAnswer)
        try await resumeAfterKill(signal: "TERM", expect: .sessionEnded)
    }

    private func resumeAfterKill(signal: String, expect: MoshResumeError) async throws {
        let server = try MoshTestServer.fromEnvironment()
        let (transport, info) = try await connect(server)
        let pid = try XCTUnwrap(info.serverPID)
        let store = MemoryResumeStore()
        let screen = HeadlessScreen.attach(transport.events)
        try await screen.waitForScreen(containing: "$ ")
        let snapshot = try await transport.suspend(store: store)
        let out = try await server.run("kill -\(signal) \(pid) && echo KILLED; true")
        XCTAssertTrue(out.contains("KILLED"), out)
        let started = Date()
        do {
            _ = try await MoshTransport.resume(snapshot: snapshot, size: TerminalSize(cols: 80, rows: 24), store: store,
                                               contactTimeout: 6)
            XCTFail("resumed a session whose server is gone")
        } catch let error as MoshResumeError {
            XCTAssertEqual(error, expect, "kill -\(signal)")
        }
        let took = Date().timeIntervalSince(started)
        if expect == .noAnswer {
            XCTAssertEqual(took, 6, accuracy: 1.5, "bounded by the contact timeout")
        } else {
            XCTAssertLessThan(took, 3, "the server's first answer")
        }
        let gone = try await server.run("i=0; while kill -0 \(pid) 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; kill -0 \(pid) 2>/dev/null && { kill -KILL \(pid); echo STILL-RUNNING; } || echo GONE; tmux -L \(Self.socket) kill-server 2>/dev/null; rm -f /tmp/tmux-$(id -u)/\(Self.socket); true")
        XCTAssertTrue(gone.contains("GONE"), "kill -\(signal): \(gone)")
    }
}
