import SwiftTerm
import XCTest
@testable import Clack

// Tapped links: which open and which only copy, finding the address in printed text
// (trailing punctuation, brackets, wrapped lines), and an OSC 8 link whose text says
// one thing: the card shows where it really goes.

final class TerminalLinkTests: XCTestCase {
    func testWebLinksOpenEverythingElseCopies() {
        XCTAssertTrue(TerminalLink(target: "https://example.com/a", fromProgram: false)!.opens)
        XCTAssertTrue(TerminalLink(target: "HTTP://example.com", fromProgram: false)!.opens)
        for target in ["ssh://deploy@build.example.net:2222", "mailto:ops@example.com", "file:///etc/passwd",
                       "javascript:alert(1)", "sftp://host/x", "src/main.c:12", "https://"] {
            let link = TerminalLink(target: target, fromProgram: false)
            XCTAssertNotNil(link, target)
            XCTAssertFalse(link!.opens, target)
        }
        XCTAssertNil(TerminalLink(target: "   ", fromProgram: false))
    }

    func testCaptionsAndCardWords() {
        let web = TerminalLink(target: "https://docs.example.com/x", fromProgram: false)!
        XCTAssertEqual(web.caption, "docs.example.com")
        XCTAssertEqual(LinkCard.title(for: web), "Open this link?")
        let ssh = TerminalLink(target: "ssh://box", fromProgram: false)!
        XCTAssertEqual(ssh.caption, "ssh link")
        XCTAssertEqual(LinkCard.title(for: ssh), "Copy this link?")
        XCTAssertTrue(LinkCard.message(for: ssh).contains("doesn't open ssh links"))
        let path = TerminalLink(target: "build/out.log", fromProgram: true)!
        XCTAssertEqual(path.caption, "Link")
    }

    func testOSC8ShowsTheRealTargetNotTheLabel() {
        // The program printed "https://bank.example.com" over a link to somewhere else.
        let link = TerminalLink(target: "https://login.example.net/verify", fromProgram: true)!
        XCTAssertEqual(link.target, "https://login.example.net/verify")
        XCTAssertEqual(link.caption, "login.example.net")
        XCTAssertTrue(LinkCard.message(for: link).contains("The program chose where this link goes"))
        XCTAssertFalse(LinkCard.message(for: TerminalLink(target: link.target, fromProgram: false)!).contains("program chose"))
    }

    private func targets(_ text: String) -> [String] {
        LinkScanner.links(in: text as NSString).map(\.target)
    }

    func testTrailingPunctuationIsNotPartOfTheAddress() {
        XCTAssertEqual(targets("Docs: https://example.com/docs."), ["https://example.com/docs"])
        XCTAssertEqual(targets("see https://example.com/a, then"), ["https://example.com/a"])
        XCTAssertEqual(targets("\"https://example.com/q?x=1\"!"), ["https://example.com/q?x=1"])
        XCTAssertEqual(targets("at <https://example.com/x>"), ["https://example.com/x"])
    }

    func testBracketsBalance() {
        XCTAssertEqual(targets("(see https://example.com/a)"), ["https://example.com/a"])
        XCTAssertEqual(targets("(see https://en.wikipedia.org/wiki/Mosh_(software)) ok"),
                       ["https://en.wikipedia.org/wiki/Mosh_(software)"])
        XCTAssertEqual(targets("[https://example.com/x]"), ["https://example.com/x"])
    }

    func testSchemesFound() {
        XCTAssertEqual(targets("ssh://deploy@host:22  mailto:ops@example.com file:///var/log/x.log"),
                       ["ssh://deploy@host:22", "mailto:ops@example.com", "file:///var/log/x.log"])
        XCTAssertEqual(targets("ping example.com and https:// alone"), [], "a bare domain, a scheme with nothing")
    }

    func testAWrappedAddressIsFoundWholeFromAnyOfItsRows() {
        let terminal = FakeFindTerminal(cols: 20, rows: 3)
        let address = "https://example.com/a/very/long/path?q=xyz"
        terminal.print("go " + address + " now")
        let rows = terminal.snapshot(.all)!.rows.map(FindRowText.init)
        let first = rows.firstIndex { !$0.isWrapped && ($0.units.first ?? 0) == UInt16(UInt8(ascii: "g")) }!
        for (offset, column) in [(0, 5), (1, 0), (1, 19), (2, 2)] {
            let row = rows[first + offset].row
            let line = FindLine.containing(row: row, in: rows)!
            XCTAssertEqual(LinkScanner.link(in: line, row: row, column: column), address, "row +\(offset) col \(column)")
        }
        let row = rows[first].row
        XCTAssertNil(LinkScanner.link(in: FindLine.containing(row: row, in: rows)!, row: row, column: 1), "on \"go\"")
    }

    func testColumnsAfterWideCharactersLandOnTheAddress() {
        let terminal = FakeFindTerminal(cols: 40, rows: 2)
        terminal.print("日本 https://example.jp/x")
        let rows = terminal.snapshot(.all)!.rows.map(FindRowText.init)
        let row = rows.last { !$0.units.isEmpty && $0.textCount > 0 }!
        let line = FindLine.containing(row: row.row, in: rows)!
        XCTAssertEqual(LinkScanner.link(in: line, row: row.row, column: 5), "https://example.jp/x")
        XCTAssertNil(LinkScanner.link(in: line, row: row.row, column: 1))
    }
}
