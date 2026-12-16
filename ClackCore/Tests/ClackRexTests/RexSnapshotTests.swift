import XCTest
import SwiftTerm
@testable import ClackRex

final class RexSnapshotTests: XCTestCase {
    final class Delegate: TerminalDelegate {
        private(set) var cursorVisible = true
        func showCursor(source: Terminal) { cursorVisible = true }
        func hideCursor(source: Terminal) { cursorVisible = false }
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func fixture(_ name: String, _ part: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: part, withExtension: "bin", subdirectory: "Fixtures/" + name))
        return try Data(contentsOf: url)
    }

    func testRestoreAcrossSnapshotBoundary() throws {
        for name in ["color", "utf8", "alternate"] {
            let snapshot = try fixture(name, "snapshot")
            let following = try fixture(name, "following")
            let nonce = try XCTUnwrap(UInt64(String(decoding: following.split(separator: 59)[1], as: UTF8.self)))
            var decoder = RexSnapshot()
            for byte in snapshot.dropLast() { XCTAssertNil(try decoder.append(Data([byte]))) }
            let restored = try XCTUnwrap(decoder.append(snapshot.suffix(1) + following))
            XCTAssertEqual(restored.live, following)
            var filter = RexOutput(nonce: nonce)
            let delegate = Delegate()
            let view = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24))
            view.feed(byteArray: Array("\u{1b}c\u{1b}[3J".utf8))
            view.feed(byteArray: Array(restored.screen))
            if name == "alternate" {
                XCTAssertTrue(view.isCurrentBufferAlternate)
                let top = String(decoding: view.getBufferAsData(), as: UTF8.self)
                XCTAssertTrue(top.hasPrefix("full-screen"), "Expected the alternate view at the top left")
            }
            for byte in restored.live {
                let output = try filter.filter(Data([byte]))
                if !output.isEmpty { view.feed(byteArray: Array(output)) }
            }
            let text = String(decoding: view.getBufferAsData(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "alternate": XCTAssertEqual(text, "shell-before\nshell-after")
            case "utf8": XCTAssertEqual(text, "partial ✓ ok")
            default:
                XCTAssertTrue(text.contains("red-after"))
                XCTAssertFalse(text.contains("1mred"))
                XCTAssertEqual(view.getCharData(col: 0, row: 1)?.attribute.fg, .ansi256(code: 1))
            }
        }
    }

    func testInvalidSnapshot() throws {
        for index in [0, 8, 15, 30] {
            var data = try fixture("color", "snapshot")
            data[index] ^= 0xff
            var decoder = RexSnapshot()
            XCTAssertThrowsError(try decoder.append(data), "offset \(index)")
        }
    }

    func testOversizedRecordFailsBeforeWaitingForPayload() throws {
        var decoder = RexSnapshot()
        // Snapshot v1, record header advertising 32 MiB on top of the header.
        let header = Data("GHOSTSNP".utf8) + [1, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0, 0]
        XCTAssertNil(try decoder.append(header.dropLast()))
        XCTAssertThrowsError(try decoder.append(header.suffix(1)))
    }

    func testOversizedAPCFailsWithOrWithoutTerminator() throws {
        for suffix in ["", "\u{1b}\\"] {
            var filter = RexOutput(nonce: 42)
            XCTAssertEqual(try filter.filter(Data("ok\u{1b}_rex1;42;".utf8)), Data("ok".utf8))
            XCTAssertThrowsError(try filter.filter(Data((String(repeating: "x", count: 65536) + suffix).utf8)))
        }
    }

    func testOtherEscapeSequencesPassThrough() throws {
        var filter = RexOutput(nonce: 42)
        let other = Data("a\u{1b}_rex1;43;{}\u{1b}\\\u{1b}[34mb".utf8)
        let ours = Data("\u{1b}_rex1;42;{}\u{1b}\\".utf8)
        XCTAssertEqual(try filter.filter(other + ours + other + ours), other + other)
    }
}
