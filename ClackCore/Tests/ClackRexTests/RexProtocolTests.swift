import ClackTransport
import XCTest
@testable import ClackRex

final class RexProtocolTests: XCTestCase {
    func testOnlyTerminalsOfferedAcrossWindowsAndLayers() throws {
        let view: [String: Any] = [
            "session_id": "s", "label": "project",
            "windows": [
                ["label": "Dev", "layers": [
                    ["blocks": [["creator_name": "other", "block_id": "skip"]]],
                    ["blocks": [["creator_name": "com.superlogical.terminal", "block_id": "a", "owner": "client"]]]
                ]],
                ["label": "Build", "layers": [
                    ["blocks": [["creator_name": "com.superlogical.terminal", "block_id": "b"]]]
                ]]
            ]
        ]
        let panes = try RexControl.panes(in: view)
        XCTAssertEqual(panes.map(\.id), ["a", "b"])
        XCTAssertEqual(panes.map(\.window), ["Dev", "Build"])
        XCTAssertEqual(panes.map(\.owner), ["client", nil])
        XCTAssertThrowsError(try RexControl.panes(in: [:]))
    }

    func testProgramStatusPrioritizesBlockedTasks() {
        let reports = [["state": "working", "title": "Tests"], ["state": "blocked", "effective_app": "agent"]]
        XCTAssertEqual(RexControl.programStatus(reports), RexProgramStatus(state: .blocked, title: "agent", progress: nil))
        XCTAssertNil(RexControl.programStatus([["state": "unrecognized"]]))
    }

    func testQuestionKindAndProgressBelongToTheReportedState() throws {
        for kind in [RexProgramStatus.Kind.permission, .question, .auth] {
            let report: [String: Any] = ["state": "blocked", "kind": kind.rawValue, "progress": 0, "msg": "Private"]
            let parsed = try XCTUnwrap(RexControl.programStatus([report]))
            XCTAssertEqual(parsed.kind, kind)
            XCTAssertNil(parsed.title)
            XCTAssertEqual(parsed.progress, 0)
        }
        let newer = try XCTUnwrap(RexControl.programStatus([["state": "blocked", "kind": "new", "progress": 101]]))
        XCTAssertNil(newer.kind)
        XCTAssertNil(newer.progress)
        for state in ["working", "done", "error"] {
            let parsed = try XCTUnwrap(RexControl.programStatus([["state": state, "kind": "auth", "progress": 100]]))
            XCTAssertNil(parsed.kind)
            XCTAssertEqual(parsed.progress, state == "working" ? 100 : nil)
        }
    }

    func testRejectsInvalidStatusTextBeforePickingTheHighestPriorityRecord() {
        for (key, value) in [("title", "line\nbreak"), ("msg", "\u{9b}"), ("msg", "tab\t"),
                             ("title", String(repeating: "é", count: 97)), ("msg", String(repeating: "x", count: 2049))] {
            let reports = [["state": "blocked", key: value], ["state": "working", "app": "compiler"]]
            XCTAssertEqual(RexControl.programStatus(reports)?.state, .working)
        }
        let report = ["state": "blocked", "title": "Build\u{2028}step", "msg": "Secret request",
                      "effective_app": "worker", "app": "other"]
        XCTAssertEqual(RexControl.programStatus([report])?.title, "Buildstep")
    }

    func testDirectoryKeepsOnlyTheProgramAndLastPathComponent() {
        let result = RexControl.processInfo([
            "foreground": ["name": "swift", "cwd": "/Users/dev/client-project/app", "argv0": "sensitive"],
            "home": "/Users/dev"
        ])
        XCTAssertEqual(result.name, "swift")
        XCTAssertEqual(result.folder, "app")
        XCTAssertEqual(RexControl.processInfo(["home": "/home/t", "child": ["cwd": "/home/t"]]).folder, "~")
        XCTAssertNil(RexControl.processInfo(["child": ["cwd": "relative/path"]]).folder)
        XCTAssertEqual(RexControl.processInfo(["child": ["cwd": "/"]]).folder, "/")
        XCTAssertEqual("  app\n\u{202E}name\u{7} ".rexLabel, "appname")
        XCTAssertEqual("test\u{2028}run\u{2029}\u{2066}42\u{2069}".rexLabel, "testrun42")
        XCTAssertEqual(String(repeating: "x", count: 1000).rexLabel.count, 160)
    }

    func testFilesGetsTheForegroundPathWithoutURLDecoding() {
        let here = "/srv/Clack 100%20/フォルダ"
        XCTAssertEqual(RexControl.directoryPath(["child": ["cwd": "/home"], "foreground": ["cwd": here]]), here)
        XCTAssertEqual(RexControl.directoryPath(["child": ["cwd": "/"]]), "/")
        for bad in ["", "file:///test", "relative", "/a\0b", "/abc\ndef", "/" + String(repeating: "a", count: 4096)] {
            XCTAssertNil(RexControl.directoryPath(["child": ["cwd": bad]]))
        }
    }

    func testPreviewTailDropsPartialUnicodeAndKeepsBlankLines() {
        let rows = (1...130).map { "row \($0)" }
        XCTAssertEqual(RexControl.tail(rows.joined(separator: "\n") + "\n\n"),
                       rows.suffix(60).joined(separator: "\n"))
        XCTAssertEqual(RexControl.tail("�fragment\nready ✓\n\n> \n", partial: true), "ready ✓\n\n> ")
        XCTAssertEqual(RexControl.tail("\n\n"), "")
        XCTAssertEqual(RexControl.tail("one line", partial: true), "one line")
    }

    func testOptionalProgramDetails() {
        let report = RexControl.programStatus([["state": "working", "title": "", "app": "compile", "progress": 68]])
        XCTAssertEqual(report?.progress, 68)
        XCTAssertEqual(report?.title, "compile")
        XCTAssertNil(RexControl.programStatus([["state": "done", "progress": 101]])?.progress)
        XCTAssertEqual(RexControl.programStatus([["state": "working"], ["state": "error"]])?.state, .error)
        XCTAssertNil(RexControl.programStatus([["state": "idle"]]))
    }

    func testReceiveBuffersAreBoundedAndLeaveRoomForTheCloseEvent() async throws {
        let backlog = RexBacklog(limit: 30)
        XCTAssertTrue(backlog.reserve(20))
        XCTAssertFalse(backlog.reserve(11))
        XCTAssertTrue(backlog.reserve(10))
        backlog.consumed(20)
        XCTAssertTrue(backlog.reserve(20))

        let (events, sink) = AsyncStream<TransportEvent>.makeStream(bufferingPolicy: .bufferingOldest(4))
        let frame = Data(repeating: 0x61, count: 32 * 1024 + 17)
        do {
            try RexTransport.deliver(frame, into: sink)
            XCTFail("Expected a controlled disconnect at the high-water mark")
        } catch {
            sink.yield(.closed(error))
        }
        sink.finish()
        var bytes = Data()
        var errors = [TransportError]()
        for await event in events {
            switch event {
            case .output(let chunk):
                XCTAssertLessThanOrEqual(chunk.count, 16384)
                bytes.append(chunk)
            case .closed(let error): errors.append(try XCTUnwrap(error as? TransportError))
            default: XCTFail("Unexpected event")
            }
        }
        XCTAssertEqual(bytes, frame)
        XCTAssertEqual(errors, [.connectionLost("Rex output overflowed. Reconnect to refresh the screen.")])
    }

    func testInputRetainsPartialUTF8() throws {
        var pending = Data([0x61, 0xe2])
        XCTAssertEqual(try RexTransport.nextInput(&pending), "a")
        pending.append(0x9c)
        XCTAssertNil(try RexTransport.nextInput(&pending))
        pending.append(0x93)
        XCTAssertEqual(try RexTransport.nextInput(&pending), "✓")
        XCTAssertTrue(pending.isEmpty)
        let large = String(repeating: "x", count: 32767)
        pending = Data((large + "🌲").utf8)
        XCTAssertEqual(try RexTransport.nextInput(&pending), large)
        XCTAssertEqual(try RexTransport.nextInput(&pending), "🌲")
        pending = Data([0x80])
        XCTAssertThrowsError(try RexTransport.nextInput(&pending))
    }
}
