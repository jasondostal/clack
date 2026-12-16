import ClackTransport
import SwiftTerm
import XCTest
@testable import ClackRex

/// Opt in only on a disposable loopback SSH fixture with a running Rex server.
/// Commands go exclusively to the shell created by this test.
final class RexIntegrationTests: XCTestCase {
    private func connect(_ select: @escaping RexSelector) async throws -> RexTransport {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CLACK_REX_TEST_PORT"].flatMap(Int.init),
              let key = env["CLACK_REX_TEST_KEY"], let user = env["CLACK_REX_TEST_USER"],
              let fingerprint = env["CLACK_REX_TEST_FINGERPRINT"] else {
            throw XCTSkip("Requires the disposable Rex integration fixture.")
        }
        let host = HostProfile(name: "fixture", hostname: "127.0.0.1", port: port, username: user,
                               auth: .key(id: UUID()), carrier: .rex)
        let credential = Credential.privateKey(openSSH: try String(contentsOfFile: key, encoding: .utf8), passphrase: nil)
        return try await RexTransport.connect(host: host, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                               knownHostKey: nil, validateHostKey: { presented, _ in
            presented.fingerprint == fingerprint
        }, select: select)
    }

    func testCreateResizeDetachAndReattach() async throws {
        let label = "Clack-" + String(UUID().uuidString.prefix(8))
        let first = try await connect { _ in .create(label) }
        let id = first.pane.id
        try await first.resize(TerminalSize(cols: 60, rows: 20))
        try await first.send(Data("CLACK_TEST=retained; stty size; printf 'first-%s\\n' \"$CLACK_TEST\"\r".utf8))
        // Keep writing while the phone detaches and the next snapshot is made.
        let counter = "for i in $(seq 1 80); do printf 'row-%03d\\n' \"$i\"; sleep 0.02; done\r"
        try await first.send(Data(counter.utf8))
        let output = try await read(first, until: "row-001")
        XCTAssertTrue(output.contains("20 60"))
        await first.close()
        await first.close()
        do {
            try await first.send(Data([13]))
            XCTFail("Write after detach succeeded")
        } catch { XCTAssertEqual(error as? TransportError, .closed) }

        let second = try await connect { browser in
            let pane = try XCTUnwrap(browser.panes.first { $0.id == id && $0.session == label })
            XCTAssertNil(pane.owner)
            return .attach(pane)
        }
        try await second.send(Data("printf 'again-%s\\n' \"$CLACK_TEST\"\r".utf8))
        let resumed = try await read(second, until: "again-retained")
        XCTAssertTrue(resumed.contains("first-retained"))
        XCTAssertFalse(resumed.contains("_rex1;"))
        let pattern = try NSRegularExpression(pattern: "row-[0-9]{3}")
        let rows = pattern.matches(in: resumed, range: NSRange(resumed.startIndex..., in: resumed))
            .map { (resumed as NSString).substring(with: $0.range) }
        XCTAssertEqual(rows, (1...80).map { String(format: "row-%03d", $0) })
        // A second client sees an owner. Taking over the same pane must
        // disconnect the first client before it can type into a shared shell.
        let third = try await connect { browser in
            let pane = try XCTUnwrap(browser.panes.first { $0.id == id })
            XCTAssertNotNil(pane.owner)
            return .attach(pane)
        }
        let reason = try await waitForClose(second)
        XCTAssertEqual(reason as? TransportError, .connectionLost("Another client took control of this Rex pane."))
        try await third.send(Data("exit\r".utf8))
        let exited = try await waitForClose(third)
        XCTAssertNil(exited)
    }

    func testPreviewBusyTerminalRefreshAndAddWindow() async throws {
        let label = "Clack-" + String(UUID().uuidString.prefix(8))
        let first = try await connect { _ in .create(label) }
        let pane = first.pane
        try await first.send(Data("cd /tmp && printf 'dir-%s\\n' ready\r".utf8))
        _ = try await read(first, until: "dir-ready")
        let cwd = await first.workingDirectory()
        XCTAssertEqual(cwd, "/tmp")
        try await first.resize(TerminalSize(cols: 63, rows: 21))
        let output = "for i in $(seq 1 500); do printf 'row-%03d 🍊 ✓ abcdefg\\n' \"$i\"; done; printf 'end-%s\\n' ok\r"
        try await first.send(Data(output.utf8))
        _ = try await read(first, until: "end-ok")
        let second = try await connect { browser in
            let busy = try XCTUnwrap(browser.panes.first { $0.id == pane.id })
            XCTAssertNotNil(busy.owner)
            XCTAssertNotNil(busy.process)
            let preview = try await browser.preview(busy)
            XCTAssertTrue(preview.contains("row-500 🍊 ✓ abcdefg"))
            XCTAssertTrue(preview.contains("end-ok"))
            XCTAssertFalse(preview.contains("row-001"))
            XCTAssertFalse(preview.contains("\u{fffd}"))
            let refreshed = try await browser.reload()
            let after = refreshed.flatMap(\.panes).first { $0.id == pane.id }
            XCTAssertEqual(after?.owner, busy.owner)
            return .newWindow(sessionID: pane.sessionID, name: "Logs")
        }
        XCTAssertEqual(second.pane.sessionID, pane.sessionID)
        XCTAssertEqual(second.pane.session, label)
        XCTAssertEqual(second.pane.window, "Logs")
        XCTAssertNotEqual(second.pane.id, pane.id)
        let renamed = try await second.renamePane(to: "  Builds ✓  ")
        XCTAssertEqual(renamed.label, "Builds ✓")
        XCTAssertEqual(renamed.id, second.pane.id)
        await second.close()
        let reopened = try await connect { browser in
            let match = try XCTUnwrap(browser.panes.first { $0.id == renamed.id })
            XCTAssertEqual(match.label, "Builds ✓")
            return .attach(match)
        }
        try await first.send(Data("stty size; printf 'size-%s\\n' ok\r".utf8))
        let response = try await read(first, until: "size-ok")
        XCTAssertTrue(response.contains("21 63"), "Preview or new window changed the first terminal's size")
        for connection in [reopened, first] {
            try await connection.send(Data("exit\r".utf8))
            let error = try await waitForClose(connection)
            XCTAssertNil(error)
        }
    }

    func testReconnectInsideFullScreenProgramPreservesShellAndModes() async throws {
        // A full-screen program paused at a prompt. Emit the modes directly so
        // the test doesn't depend on a particular editor or shell startup file.
        let first = try await connect { _ in .create("Editor-" + String(UUID().uuidString.prefix(8))) }
        let id = first.pane.id
        let enter = "printf '\\033[2J\\033[Hshell-%s\\r\\n\\033[?1049h\\033[?2004h\\033[?1h\\033[?25l\\033[2J\\033[17;2Hbottom\\033[4;11r\\033[3;5H\\033[34mfull-%s\\033[0m' context screen; " +
            "IFS= read -r answer; printf '\\033[r\\033[?1l\\033[?25h\\033[?2004l\\033[?1049l\\r\\nreply-%s\\r\\n' \"$answer\"\r"
        try await first.send(Data(enter.utf8))
        _ = try await read(first, until: "full-screen")
        await first.close()

        let reopened = try await connect { browser in
            .attach(try XCTUnwrap(browser.panes.first { $0.id == id }))
        }
        let restored = try await read(reopened, until: "full-screen")
        let delegate = RexSnapshotTests.Delegate()
        let display = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24))
        display.feed(byteArray: Array(restored.utf8))
        XCTAssertTrue(display.isCurrentBufferAlternate)
        XCTAssertTrue(display.bracketedPasteMode)
        XCTAssertTrue(display.applicationCursor)
        XCTAssertFalse(delegate.cursorVisible)
        XCTAssertEqual(display.getCursorLocation().x, 15)
        XCTAssertEqual(display.getCursorLocation().y, 2)
        XCTAssertEqual(display.getText(col: 1, row: 16), "b")
        XCTAssertEqual(display.getCharData(col: 4, row: 2)?.attribute.fg, .ansi256(code: 4))
        XCTAssertTrue(String(decoding: display.getBufferAsData(), as: UTF8.self).contains("full-screen"))
        XCTAssertTrue(String(decoding: display.getBufferAsData(kind: .normal), as: UTF8.self).contains("shell-context"))

        // Probe the restored scrolling region locally. A newline on its
        // last row moves only the rows between 4 and 11.
        display.feed(byteArray: Array("\u{1b}[4;1Hmove\u{1b}[11;1Hlast\r\nend".utf8))
        XCTAssertEqual(display.getText(col: 0, row: 9), "l")
        XCTAssertEqual(display.getText(col: 0, row: 10), "e")
        XCTAssertEqual(display.getText(col: 4, row: 2), "f")

        try await reopened.send(Data("café✓\r".utf8))
        let response = try await read(reopened, until: "reply-café✓")
        display.feed(byteArray: Array(response.utf8))
        XCTAssertFalse(display.isCurrentBufferAlternate)
        XCTAssertTrue(delegate.cursorVisible)
        XCTAssertFalse(display.applicationCursor)
        XCTAssertEqual(display.getText(col: 0, row: 2), "r")
        let shell = String(decoding: display.getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(shell.contains("shell-context"))
        XCTAssertTrue(shell.contains("reply-café✓"))
        XCTAssertFalse(shell.contains("full-screen"))
        try await reopened.send(Data("exit\r".utf8))
        let result = try await waitForClose(reopened)
        XCTAssertNil(result)
    }

    /// Reading from an individual stream here also proves the update
    /// arrived on that connection without a refresh or terminal keystroke.
    private static func next<T: Sendable>(_ stream: AsyncStream<T>, line: UInt = #line) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                for await value in stream { return value }
                throw TransportError.closed
            }
            group.addTask {
                try await Task.sleep(for: .seconds(6))
                throw TransportError.connectionLost("No program status update at line \(line).")
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw TransportError.closed }
            return value
        }
    }

    func testLiveProgramReportsAcrossTwoClientsAndReattach() async throws {
        let label = "Status-" + String(UUID().uuidString.prefix(8))
        let first = try await connect { _ in .create(label) }
        let id = first.pane.id
        let empty = try await Self.next(first.statusUpdates)
        XCTAssertNil(empty)

        // One task keeps working while another needs permission. A burst of
        // updates for the same ID must converge on the server's last report.
        let script = #"report(){ printf '\033]7501;%s\033\\' "$1"; }; "# +
            #"report state=blocked:id=review:app=helper:kind=permission:msg=QXBwbHk/; "# +
            #"i=0; while [ "$i" -lt 64 ]; do report state=working:id=compile:app=builder:progress=$i; i=$((i+1)); done; "# +
            #"read -r answer; report state=clear:id=review; read -r answer; report state=clear; printf 'reply-%s\n' "$answer""#
        try await first.send(Data((script + "\r").utf8))
        let prompt = try await Self.next(first.statusUpdates)
        XCTAssertEqual(prompt, RexProgramStatus(state: .blocked, title: "helper", progress: nil, kind: .permission))

        let second = try await connect { browser in
            let original = try XCTUnwrap(browser.panes.first { $0.id == id })
            XCTAssertEqual(original.status, prompt)
            let updates = try XCTUnwrap(browser.updates)
            try await first.send(Data("answered\r".utf8))
            let active = try await Self.next(first.statusUpdates)
            XCTAssertEqual(active, RexProgramStatus(state: .working, title: "builder", progress: 63))
            let directory = try await Self.next(updates)
            let current = try XCTUnwrap(directory.flatMap(\.panes).first { $0.id == id })
            XCTAssertEqual(current.status, active)
            XCTAssertEqual(current.owner, original.owner)
            // A preview and a confirmed tap from just before the report
            // changed are still valid. Input goes only to the first shell.
            _ = try await browser.preview(original)
            await first.close()
            return .attach(original)
        }
        let restored = try await Self.next(second.statusUpdates)
        XCTAssertEqual(restored, RexProgramStatus(state: .working, title: "builder", progress: 63))
        try await second.send(Data("received\r".utf8))
        let cleared = try await Self.next(second.statusUpdates)
        XCTAssertNil(cleared)
        _ = try await read(second, until: "reply-received")
        try await second.send(Data("exit\r".utf8))
        let result = try await waitForClose(second)
        XCTAssertNil(result)
    }

    @MainActor
    func testSiblingReportsStayInTheirPaneAndStopOnDetach() async throws {
        let first = try await connect { _ in .create("Team-" + String(UUID().uuidString.prefix(8))) }
        let initial = try await Self.next(first.statusUpdates)
        XCTAssertNil(initial)
        var picker: RexBrowser?
        let second = try await connect { browser in
            picker = browser
            return .newWindow(sessionID: first.pane.sessionID, name: "Another")
        }
        let other = try await Self.next(second.statusUpdates)
        XCTAssertNil(other)
        let stale = try XCTUnwrap(picker)
        do {
            _ = try await stale.reload()
            XCTFail("Reopened a picker that had already handed control to a terminal")
        } catch { XCTAssertEqual(error as? TransportError, .closed) }

        // Both connections receive events for this session. Only the affected
        // pane should present a request, and idle should make it go away.
        let ask = #"printf '\033]7501;state=blocked:app=test:kind=auth\033\\'; read -r a; printf '\033]7501;state=idle\033\\'"#
        try await second.send(Data((ask + "\r").utf8))
        let prompt = try await Self.next(second.statusUpdates)
        XCTAssertEqual(prompt?.kind, .auth)
        try await first.send(Data("printf '\\033]7501;state=done:app=tests\\033\\\\'\r".utf8))
        let finished = try await Self.next(first.statusUpdates)
        XCTAssertEqual(finished?.state, .done)
        try await second.send(Data("skip\r".utf8))
        let idle = try await Self.next(second.statusUpdates)
        XCTAssertNil(idle)
        await second.close()
        do {
            _ = try await Self.next(second.statusUpdates)
            XCTFail("Kept listening to a detached pane")
        } catch { XCTAssertEqual(error as? TransportError, .closed) }
        try await first.send(Data("exit\r".utf8))
        let result = try await waitForClose(first)
        XCTAssertNil(result)
    }

    func testImmediateDetachDrainsAcceptedInput() async throws {
        let label = "Clack-" + String(UUID().uuidString.prefix(8))
        let first = try await connect { _ in .create(label) }
        let id = first.pane.id
        // Consecutive keyboard events are accepted while the first RPC is
        // still in flight. Detaching immediately must not lose the Return.
        try await first.send(Data("CLACK_LAST=delivered".utf8))
        try await first.send(Data([13]))
        await first.close()
        let returned = try await connect { browser in
            .attach(try XCTUnwrap(browser.panes.first { $0.id == id }))
        }
        // Ctrl-U discards a dangling command line, should one exist.
        try await returned.send(Data("\u{15}printf 'last=%s\\nready-%s\\n' \"${CLACK_LAST:-lost}\" now\r".utf8))
        let result = try await read(returned, until: "ready-now")
        XCTAssertTrue(result.contains("last=delivered"))
        try await returned.send(Data("exit\r".utf8))
        let error = try await waitForClose(returned)
        XCTAssertNil(error)
    }

    @MainActor
    func testStaleFreeSelectionCannotStealAPane() async throws {
        let original = try await connect { _ in .create("") }
        let pane = original.pane
        XCTAssertFalse(pane.session.isEmpty)
        await original.close()

        // The phone loads a list. Another client connects before the user
        // taps a row that still says the pane is free.
        var desktop: RexTransport?
        do {
            let wrong = try await connect { [self] browser in
                let stale = try XCTUnwrap(browser.panes.first { $0.id == pane.id })
                XCTAssertNil(stale.owner)
                desktop = try await connect { current in
                    .attach(try XCTUnwrap(current.panes.first { $0.id == pane.id }))
                }
                return .attach(stale)
            }
            await wrong.close()
            XCTFail("Took control without asking")
        } catch let error as TransportError {
            XCTAssertEqual(error, .connectFailed("The Rex pane changed. Reconnect and choose it again."))
        }
        let owner = try XCTUnwrap(desktop)
        try await owner.send(Data("printf 'retained-%s\\n' owner\r".utf8))
        _ = try await read(owner, until: "retained-owner")
        try await owner.send(Data("exit\r".utf8))
        let reason = try await waitForClose(owner)
        XCTAssertNil(reason)
    }

    func testLargeBurstDeliversEveryLineAndTheFinalOutput() async throws {
        let terminal = try await connect { _ in .create("Burst-" + String(UUID().uuidString.prefix(8))) }
        // More than a megabyte, enough to run across many SSH and WebSocket frames.
        // Exit immediately. The last output and the close event take different paths.
        let rows = 24000
        let command = "awk 'BEGIN { for(i=1; i<=\(rows); i++) printf \"log-%05d 0123456789abcdef0123456789abcdef ✓\\n\",i }'; printf 'done-%s\\n' ok; exit\r"
        try await terminal.send(Data(command.utf8))
        let captured = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                var bytes = Data()
                for await event in terminal.events {
                    switch event {
                    case .output(let data): bytes.append(data)
                    case .closed(let error):
                        if let error { throw error }
                        return bytes
                    default: break
                    }
                }
                throw TransportError.closed
            }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                throw TransportError.connectionLost("The burst test timed out.")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? Data()
        }
        let text = String(decoding: captured, as: UTF8.self)
        XCTAssertTrue(text.contains("done-ok"))
        XCTAssertFalse(text.contains("\u{fffd}"))
        let pattern = try NSRegularExpression(pattern: "log-([0-9]{5}) 0123456789abcdef0123456789abcdef ✓")
        let ns = text as NSString
        let indices = pattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .compactMap { Int(ns.substring(with: $0.range(at: 1))) }
        XCTAssertEqual(indices.count, rows)
        XCTAssertTrue(indices.elementsEqual(1...rows), "Expected each row exactly once, in order")
    }

    private func waitForClose(_ transport: RexTransport) async throws -> Error? {
        try await withThrowingTaskGroup(of: Error?.self) { group in
            group.addTask {
                for await event in transport.events {
                    if case .closed(let error) = event { return error }
                }
                throw TransportError.closed
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw TransportError.connectionLost("No close event.")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func read(_ transport: RexTransport, until marker: String) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var bytes = Data()
                for await event in transport.events {
                    switch event {
                    case .output(let data):
                        bytes.append(data)
                        if bytes.range(of: Data(marker.utf8)) != nil { return String(decoding: bytes, as: UTF8.self) }
                    case .closed(let error): throw error ?? TransportError.closed
                    default: break
                    }
                }
                throw TransportError.closed
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw TransportError.connectionLost("No reply from the test shell.")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? ""
        }
    }
}
