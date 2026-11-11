import ClackTransport
import XCTest
@testable import Clack

/// The demo session's `ls`, which shows the same home folder as Demo files.
final class DemoListingTests: XCTestCase {
    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    func testShortListingHidesDotfilesAndFitsTheWidth() {
        let text = DemoListing.home(long: false, all: false, cols: 40)
        let lines = plain(text).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertFalse(plain(text).contains(".bashrc"))
        for name in ["projects", "backups", "README.txt", "todo.txt", "www", "Downloads"] {
            XCTAssertTrue(plain(text).contains(name), name)
        }
        XCTAssertGreaterThan(lines.count, 1)
        for line in lines { XCTAssertLessThanOrEqual(line.count, 40, line) }
        // Folders in bold blue, the link in cyan, as on a server.
        XCTAssertTrue(text.contains("\u{1b}[1;34mprojects\u{1b}[0m"))
        XCTAssertTrue(text.contains("\u{1b}[1;36mwww\u{1b}[0m"))
    }

    func testListingIsSortedLikeLs() throws {
        let names = plain(DemoListing.home(long: true, all: true, cols: 80)).components(separatedBy: "\r\n")
            .dropFirst().compactMap { $0.split(separator: " ").last.map(String.init) }
        // Leading dots and case ignored: backups before .bashrc, Downloads among the d's.
        XCTAssertEqual(Array(names.prefix(4)), [".", "..", "backups", ".bashrc"])
        let downloads = try XCTUnwrap(names.firstIndex(of: "Downloads"))
        XCTAssertLessThan(downloads, try XCTUnwrap(names.firstIndex(of: "locked")))
    }

    func testLongListing() {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let text = plain(DemoListing.home(long: true, all: true, cols: 80, now: now))
        let lines = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertTrue(lines[0].hasPrefix("total "))
        XCTAssertTrue(lines.contains { $0.hasPrefix("drwx------ 2 demo demo") && $0.hasSuffix(" .ssh") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("-rw-r--r-- 1 demo demo") && $0.hasSuffix(" todo.txt") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("lrwxrwxrwx") && $0.hasSuffix("www -> /home/demo/projects/website") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("d---------") && $0.hasSuffix(" locked") })
        // Sizes right-aligned in one column.
        let nameColumn = lines.dropFirst().map { $0.range(of: " demo demo ")!.upperBound.utf16Offset(in: $0) }
        XCTAssertEqual(Set(nameColumn).count, 1)
    }

    func testDatesLookLikeLs() {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        XCTAssertEqual(DemoListing.permissionString(0o755), "rwxr-xr-x")
        XCTAssertEqual(DemoListing.permissionString(0o600), "rw-------")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let ninth = calendar.date(from: DateComponents(year: 2026, month: 10, day: 9, hour: 13, minute: 2))!
        XCTAssertEqual(DemoListing.dateText(ninth, now: now), "Oct  9 13:02")
        let longAgo = calendar.date(from: DateComponents(year: 2025, month: 3, day: 21, hour: 8))!
        XCTAssertEqual(DemoListing.dateText(longAgo, now: now), "Mar 21  2025")
    }

    func testDemoSessionRunsLs() async throws {
        let transport = DemoTransport(size: TerminalSize(cols: 60, rows: 20))
        try await transport.send(Data("ls\r".utf8))
        try await transport.send(Data("ls -la\r".utf8))
        try await transport.send(Data("ls /etc\r".utf8))
        try await transport.send(Data("help\r".utf8))
        await transport.close()
        var output = Data()
        for await event in transport.events {
            if case .output(let data) = event { output.append(data) }
        }
        let text = plain(String(decoding: output, as: UTF8.self))
        XCTAssertTrue(text.contains("README.txt"))
        XCTAssertTrue(text.contains(".bashrc"))
        XCTAssertTrue(text.contains("www -> /home/demo/projects/website"))
        XCTAssertTrue(text.contains("demo: ls /etc: not a real shell"))
        XCTAssertTrue(text.contains("  ls      the demo home folder"))
    }
}
