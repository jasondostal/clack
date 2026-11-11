import ClackTransport
import XCTest
@testable import Clack

// Snippets: the model and its limits, the send encoding (down to the transport), and
// the picker's search. Store and sync tests are in SnippetSyncTests.swift.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func snip(_ name: String, _ body: String? = nil, pressReturn: Bool = true) -> Snippet {
    Snippet(name: name, body: body ?? name, pressReturn: pressReturn)
}

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

// MARK: - Model

final class SnippetModelTests: XCTestCase {
    func testDecodesWithDefaultsAndIgnoresFieldsFromLaterVersions() throws {
        let id = UUID()
        let old = Data(#"{"id":"\#(id.uuidString)","name":"x","body":"ls"}"#.utf8)
        let decoded = try JSONDecoder().decode(Snippet.self, from: old)
        XCTAssertEqual(decoded, Snippet(id: id, name: "x", body: "ls", pressReturn: true), "Return defaults to on")
        let later = Data(#"{"id":"\#(id.uuidString)","name":"x","body":"ls","pressReturn":false,"hosts":["a"]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Snippet.self, from: later).pressReturn, false)
        XCTAssertTrue(Snippet(name: "n", body: "b").pressReturn, "new snippets press Return")
    }

    func testTitleAndPreview() {
        XCTAssertEqual(snip("", "git status\ngit log").title, "git status", "no name: the first line")
        XCTAssertEqual(snip("  ", "\r\nls").title, "")
        XCTAssertEqual(snip("deploy", "cd ~/src\r\nmake").preview, "cd ~/src  ↵ make")
        XCTAssertEqual(snip("x", "a\n\nb\n\n").lineCount, 3, "inner blank lines count, trailing ones don't")
    }

    func testBodyCapIsInBytes() {
        let exact = String(repeating: "a", count: SnippetLimits.maxBodyBytes)
        XCTAssertNil(SnippetValidation.bodyProblem(exact))
        XCTAssertNotNil(SnippetValidation.bodyProblem(exact + "a"))
        // 2-byte characters: 2048 fit, 2049 don't.
        XCTAssertNil(SnippetValidation.bodyProblem(String(repeating: "é", count: 2048)))
        let over = SnippetValidation.bodyProblem(String(repeating: "é", count: 2049))
        XCTAssertNotNil(over)
        XCTAssertTrue(over!.contains("4 KB"), "the message says what the cap is: \(over!)")
        XCTAssertNotNil(SnippetValidation.bodyProblem(" \n\t"), "a body with nothing in it")
        XCTAssertNil(SnippetValidation.nameProblem(String(repeating: "n", count: SnippetLimits.maxNameLength)))
        XCTAssertNotNil(SnippetValidation.nameProblem(String(repeating: "n", count: SnippetLimits.maxNameLength + 1)))
        XCTAssertEqual(SnippetLimits.describe(bytes: 812), "812 B")
        XCTAssertEqual(SnippetLimits.describe(bytes: 4096), "4.0 KB")
    }

    func testAFullSizeSnippetFitsOneSyncRecordWithRoomToSpare() {
        let body = String(repeating: "x", count: SnippetLimits.maxBodyBytes)
        let record = SnippetRecord(snippet: Snippet(name: String(repeating: "n", count: 80), body: body),
                                   modified: t0, rank: 3, rankModified: t0)
        let size = SyncCoding.encode(record).count
        XCTAssertLessThan(size, 4600)
        XCTAssertLessThan(size, CloudLimits.maxRecordBytes)
        XCTAssertLessThanOrEqual(SyncKeys.snippet(UUID()).utf8.count, CloudLimits.maxKeyBytes)
        let id = UUID()
        XCTAssertEqual(SyncKeys.snippetID(SyncKeys.snippet(id)), id)
        XCTAssertNil(SyncKeys.snippetID(SyncKeys.host(id)))
        XCTAssertNil(SyncKeys.hostID(SyncKeys.snippet(id)), "hosts never pick up a snippet key")
    }
}

// MARK: - Sending

final class SnippetInputTests: XCTestCase {
    func testOneLineIsTypedThenReturnWhenAsked() {
        XCTAssertEqual(SnippetInput.bytes(body: "df -h", pressReturn: true, bracketedPaste: false), bytes("df -h\r"))
        XCTAssertEqual(SnippetInput.bytes(body: "df -h", pressReturn: false, bracketedPaste: false), bytes("df -h"))
        // One line is typed, not pasted, even when the program asked for bracketed paste.
        XCTAssertEqual(SnippetInput.bytes(body: "df -h", pressReturn: true, bracketedPaste: true), bytes("df -h\r"))
        XCTAssertEqual(SnippetInput.bytes(body: "ls ünïcode ✓", pressReturn: false, bracketedPaste: false),
                       bytes("ls ünïcode ✓"))
    }

    func testTrailingLineBreaksAreLeftToTheReturnSwitch() {
        XCTAssertEqual(SnippetInput.bytes(body: "ls\n", pressReturn: false, bracketedPaste: false), bytes("ls"))
        XCTAssertEqual(SnippetInput.bytes(body: "ls\r\n\n", pressReturn: true, bracketedPaste: false), bytes("ls\r"))
        XCTAssertEqual(SnippetInput.bytes(body: "", pressReturn: true, bracketedPaste: false), [0x0d])
        XCTAssertEqual(SnippetInput.bytes(body: "", pressReturn: false, bracketedPaste: false), [])
    }

    func testSeveralLinesAreJoinedWithCRLikeAPaste() {
        let body = "cd ~/src\r\ngit pull\nmake"
        XCTAssertEqual(SnippetInput.bytes(body: body, pressReturn: true, bracketedPaste: false),
                       bytes("cd ~/src\rgit pull\rmake\r"))
        XCTAssertEqual(SnippetInput.bytes(body: body, pressReturn: false, bracketedPaste: false),
                       bytes("cd ~/src\rgit pull\rmake"))
    }

    func testBracketedPasteWrapsTheLinesAndReturnGoesAfterTheMarkers() {
        let body = "cd ~/src\ngit pull"
        XCTAssertEqual(SnippetInput.bytes(body: body, pressReturn: true, bracketedPaste: true),
                       bytes("\u{1b}[200~cd ~/src\rgit pull\u{1b}[201~\r"))
        XCTAssertEqual(SnippetInput.bytes(body: body, pressReturn: false, bracketedPaste: true),
                       bytes("\u{1b}[200~cd ~/src\rgit pull\u{1b}[201~"))
        // An end marker in the body can't close the paste early.
        XCTAssertEqual(SnippetInput.bytes(body: "a\u{1b}[201~\nb", pressReturn: false, bracketedPaste: true),
                       bytes("\u{1b}[200~a\rb\u{1b}[201~"))
    }

    func testInsertWithoutReturnIgnoresTheSnippetsFlag() {
        let on = snip("x", "make test", pressReturn: true)
        let off = snip("y", "make test", pressReturn: false)
        XCTAssertEqual(SnippetInput.bytes(for: on, insertOnly: false, bracketedPaste: false), bytes("make test\r"))
        XCTAssertEqual(SnippetInput.bytes(for: on, insertOnly: true, bracketedPaste: false), bytes("make test"))
        XCTAssertEqual(SnippetInput.bytes(for: off, insertOnly: false, bracketedPaste: false), bytes("make test"))
        XCTAssertEqual(SnippetInput.bytes(for: off, insertOnly: true, bracketedPaste: false), bytes("make test"))
        let lines = snip("z", "a\nb", pressReturn: true)
        XCTAssertEqual(SnippetInput.bytes(for: lines, insertOnly: true, bracketedPaste: true),
                       bytes("\u{1b}[200~a\rb\u{1b}[201~"))
    }

    /// Through the terminal view, as the panel does it: the bytes reach the transport
    /// unchanged, by the same path as typing (the view's send → the session's writer).
    @MainActor
    func testSendingGoesThroughTheTerminalToTheTransport() async throws {
        let transport = CapturingTransport()
        let session = TerminalSession(title: "t") { _ in transport }
        let controls = TerminalControls()
        let view = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200),
                                       font: Typeface.terminal(size: 13), options: .default)
        let coordinator = TerminalViewRepresentable.Coordinator(session: session, controls: controls)
        view.terminalDelegate = coordinator
        coordinator.view = view
        controls.view = view
        session.attach(coordinator)
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        for _ in 0..<200 where session.state != .running { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.state, .running)
        // A one-shot ctrl doesn't turn the snippet into control codes, and is used up.
        view.controlLatch.tap(at: 0)
        controls.send(snip("st", "git status"))
        controls.send(snip("ins", "make "), insertOnly: false)
        controls.send(snip("two", "a\nb"), insertOnly: true)
        let expected = bytes("git status\r") + bytes("make \r") + bytes("a\rb")
        for _ in 0..<200 where transport.sent.count < expected.count { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.sent, expected)
        XCTAssertEqual(view.controlLatch.state, .off)
        XCTAssertFalse(controls.bracketedPaste)
        // The program turns bracketed paste on: several lines go in markers.
        coordinator.feed(Data("\u{1b}[?2004h".utf8))
        XCTAssertTrue(controls.bracketedPaste)
        transport.clear()
        controls.send(snip("two", "a\nb"))
        let pasted = bytes("\u{1b}[200~a\rb\u{1b}[201~\r")
        for _ in 0..<200 where transport.sent.count < pasted.count { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.sent, pasted)
        session.disconnect()
        view.terminalDelegate = nil
        _ = view.updateUiClosed()
    }
}

/// Records what the session sends.
final class CapturingTransport: TerminalTransport, @unchecked Sendable {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let lock = NSLock()
    private var _sent: [UInt8] = []
    var sent: [UInt8] { lock.withLock { _sent } }

    init() {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
    }

    func clear() { lock.withLock { _sent = [] } }
    func send(_ bytes: Data) async throws { lock.withLock { _sent += Array(bytes) } }
    func resize(_ size: TerminalSize) async throws {}
    func close() async {
        continuation.yield(.closed(nil))
        continuation.finish()
    }
}

// MARK: - Search

final class SnippetFilterTests: XCTestCase {
    private let list = [
        snip("attach tmux", "tmux attach || tmux new"),
        snip("disk space", "df -h"),
        snip("", "git status"),
        snip("Café menu", "curl https://example.net/menu"),
        snip("logs", "journalctl -f | grep tmux"),
    ]

    func testEmptyQueryIsTheWholeListInOrder() {
        XCTAssertEqual(SnippetFilter.filter(list, query: ""), list)
        XCTAssertEqual(SnippetFilter.filter(list, query: "   "), list)
    }

    func testNameMatchesComeFirstThenBodyMatchesEachInListOrder() {
        XCTAssertEqual(SnippetFilter.filter(list, query: "tmux").map(\.title), ["attach tmux", "logs"])
        XCTAssertEqual(SnippetFilter.filter(list, query: "STATUS").map(\.title), ["git status"],
                       "a nameless snippet matches by its first line, any case")
        XCTAssertEqual(SnippetFilter.filter(list, query: "cafe").map(\.title), ["Café menu"], "accents optional")
        XCTAssertEqual(SnippetFilter.filter(list, query: "df").map(\.title), ["disk space"])
        XCTAssertEqual(SnippetFilter.filter(list, query: "nothing like it"), [])
    }

    func testEveryWordMustMatchSomewhere() {
        XCTAssertEqual(SnippetFilter.filter(list, query: "tmux grep").map(\.title), ["logs"])
        XCTAssertEqual(SnippetFilter.filter(list, query: "attach new").map(\.title), ["attach tmux"])
    }

    func testSearchShowsOnlyForALongList() {
        XCTAssertGreaterThanOrEqual(SnippetFilter.searchThreshold, 5)
        XCTAssertLessThanOrEqual(SnippetFilter.searchThreshold, 8)
    }
}
