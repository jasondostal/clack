import ClackMosh
import ClackTransport
import Security
import SwiftTerm
import UIKit
import XCTest
@testable import Clack

// MARK: Storage

final class ResumeStorageTests: XCTestCase {
    /// The library makes these; its memberwise init isn't public, so decode one.
    private func secret(_ id: UUID = UUID(), floor: UInt64 = 10) -> MoshResumeSecret {
        let json = """
        {"version":\(MoshResumeSecret.currentVersion),"sessionID":"\(id.uuidString)","key":"AAAAAAAAAAAAAAAAAAAAAA",\
        "generation":0,"sequenceFloor":\(floor),"userStateFloor":3}
        """
        return try! JSONDecoder().decode(MoshResumeSecret.self, from: Data(json.utf8))
    }

    func testKeychainSecretsAreThisDeviceOnlyAndNeverSynchronizable() throws {
        let store = KeychainResumeStore(service: "dev.ducktyping.clack.tests.resume-\(UUID().uuidString)")
        let id = UUID()
        defer { try? store.delete(sessionID: id) }
        XCTAssertNil(try store.load(sessionID: id))
        try store.save(secret(id, floor: 10))
        XCTAssertEqual(try store.load(sessionID: id)?.sequenceFloor, 10)
        try store.save(secret(id, floor: 70_000))
        XCTAssertEqual(try store.load(sessionID: id)?.sequenceFloor, 70_000, "each save replaces the last")
        XCTAssertEqual(try store.sessionIDs(), [id], "one item per session")

        let attributes = try XCTUnwrap(try store.attributes(sessionID: id))
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let sync = attributes[kSecAttrSynchronizable as String]
        XCTAssertTrue(sync == nil || (sync as? NSNumber)?.boolValue == false, "not synchronizable: \(String(describing: sync))")

        try store.delete(sessionID: id)
        XCTAssertNil(try store.load(sessionID: id))
        XCTAssertNoThrow(try store.delete(sessionID: id), "deleting nothing is fine")
    }

    func testSaveIsSafeFromAnotherQueue() throws {
        let store = KeychainResumeStore(service: "dev.ducktyping.clack.tests.resume-\(UUID().uuidString)")
        let id = UUID()
        defer { try? store.delete(sessionID: id) }
        let queue = DispatchQueue(label: "like the transport's")
        var failure: Error?
        queue.sync {
            do {
                for floor in 1...20 { try store.save(secret(id, floor: UInt64(floor))) }
            } catch { failure = error }
        }
        XCTAssertNil(failure)
        XCTAssertEqual(try store.load(sessionID: id)?.sequenceFloor, 20, "durable when save returned")
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("clack-resume-\(UUID().uuidString)", isDirectory: true)
    }

    private func record(_ id: UUID = UUID(), at date: Date) -> SuspendedSession {
        SuspendedSession(id: id, host: HostProfile(name: "n", hostname: "n.example", username: "u", auth: .password, carrier: .mosh),
                         isSavedHost: false, title: "n", suspendedAt: date, reason: .background, autoResume: true,
                         preview: ScreenPreview(rows: [Data("x".utf8)], cursorRow: 0, cursorCol: 1),
                         snapshot: Data([1, 2, 3]), cols: 80, rows: 24)
    }

    func testSessionsParkedAtTheSameTimeKeepTheirTabOrder() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = SuspendedSessionIndex(directory: dir)
        let date = Date(timeIntervalSince1970: 2000)
        var cards = (0..<8).map { _ in record(at: date) }
        for i in cards.indices {
            cards[i].order = i
            cards[i].reason = .quit
            cards[i].autoResume = false
        }
        let legacy = record(at: date)
        let newer = record(at: date.addingTimeInterval(1))
        for card in [legacy, newer] + cards.reversed() { try index.save(card) }
        XCTAssertEqual(index.all().records, [newer] + cards + [legacy])
    }

    func testIndexKeepsOneProtectedFilePerSessionOutOfBackups() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = SuspendedSessionIndex(directory: dir)
        let a = record(at: Date(timeIntervalSince1970: 1_000))
        let b = record(at: Date(timeIntervalSince1970: 2_000))
        try index.save(a)
        try index.save(b)
        var changed = a
        changed.autoResume = false
        try index.save(changed)
        XCTAssertEqual(index.all().records.map(\.id), [b.id, a.id], "newest first")
        XCTAssertEqual(index.load(id: a.id), changed, "replaced in place")
        XCTAssertEqual(Set(index.ids()), [a.id, b.id])

        let file = index.url(for: a.id)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let protection = try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType
        if let protection {   // the simulator may not report it
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        }

        index.delete(id: a.id)
        XCTAssertNil(index.load(id: a.id))
        XCTAssertEqual(index.all().records.map(\.id), [b.id])
    }

    func testVaultDropsUnreadableFilesAndOrphanedSecrets() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = KeychainResumeStore(service: "dev.ducktyping.clack.tests.resume-\(UUID().uuidString)")
        let vault = ResumeVault(secrets: secrets, index: SuspendedSessionIndex(directory: dir))
        let good = record(at: Date())
        try vault.save(good)
        try secrets.save(secret(good.id))
        let broken = UUID()
        try Data("not json".utf8).write(to: vault.index.url(for: broken))
        try secrets.save(secret(broken))
        let orphan = UUID(), inUse = UUID()
        try secrets.save(secret(orphan))
        try secrets.save(secret(inUse))
        defer { for id in [good.id, broken, orphan, inUse] { try? secrets.delete(sessionID: id) } }

        XCTAssertEqual(vault.records().map(\.id), [good.id])
        XCTAssertNil(try secrets.load(sessionID: broken), "an unreadable file takes its secret with it")
        vault.forgetOrphans(inUse: [inUse])
        XCTAssertNil(try secrets.load(sessionID: orphan))
        XCTAssertNotNil(try secrets.load(sessionID: inUse), "a running session's secret stays")
        XCTAssertNotNil(try secrets.load(sessionID: good.id))

        vault.deleteRecord(id: good.id)
        XCTAssertNil(vault.record(id: good.id))
        XCTAssertNotNil(try secrets.load(sessionID: good.id), "deleteRecord keeps the secret")
        try vault.save(good)
        vault.forget(id: good.id)
        XCTAssertNil(vault.record(id: good.id))
        XCTAssertNil(try secrets.load(sessionID: good.id))
    }

    func testMoshFailuresAreSortedAsTheLibraryAsks() {
        let engine = MoshResumeEngine()
        XCTAssertEqual(engine.classify(MoshResumeError.noAnswer), .unreachable)
        XCTAssertEqual(engine.classify(MoshResumeError.sessionEnded), .ended)
        XCTAssertEqual(engine.classify(MoshResumeError.serverRejected), .rejected)
        XCTAssertEqual(engine.classify(MoshResumeError.snapshotStale), .stale)
        XCTAssertEqual(engine.classify(MoshResumeError.snapshotInvalid("x")), .unreadable)
        XCTAssertEqual(engine.classify(MoshResumeError.storeFailed("x")), .storeFailed)
        if case .other = engine.classify(TransportError.closed) {} else { XCTFail("anything else: other") }
        XCTAssertTrue(MoshResumeError.storeFailed("x").localizedDescription.contains("Keychain"),
                      "a session ended by it says so in plain words")
    }

    func testAnUnreadableSnapshotIsReportedAsSuch() async {
        do {
            _ = try await MoshResumeEngine().resume(snapshot: Data("junk".utf8), size: TerminalSize(cols: 80, rows: 24),
                                                    contactTimeout: 1)
            XCTFail("resumed junk")
        } catch {
            XCTAssertEqual(MoshResumeEngine().classify(error), .unreadable)
        }
    }
}

// MARK: Screen preview

private final class NullTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

final class ScreenPreviewTests: XCTestCase {
    private let delegate = NullTerminalDelegate()

    private func terminal(cols: Int = 20, rows: Int = 5) -> Terminal {
        Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: 100))
    }

    private func live(_ t: Terminal) -> TerminalContentSnapshot { t.contentSnapshot(region: .history(maximumScrollbackRows: -1)) }

    func testAScreenComesBackWithItsColoursAndCursor() {
        let source = terminal()
        source.feed(text: "scrolled away\r\nkept 2\r\nkept 3\r\n")
        source.feed(text: "\u{1b}[1;31mred\u{1b}[0m plain \u{1b}[7minv\u{1b}[0m\r\n")
        source.feed(text: "\u{1b}[38;5;200mx\u{1b}[48;2;1;2;3my\u{1b}[0m 日本\r\n$ ls")
        let preview = ScreenPreview(live(source))
        XCTAssertEqual(preview.rows.count, 5)

        let target = terminal()
        target.feed(text: "old junk everywhere\r\n\u{1b}[44mblue")
        target.feed(byteArray: Array(preview.bytes()))
        let a = live(source), b = live(target)
        XCTAssertEqual(b.rows.map(\.text), a.rows.map(\.text))
        for (ra, rb) in zip(a.rows, b.rows) {
            for (ca, cb) in zip(ra.cells, rb.cells) where !ca.isBlank {
                XCTAssertEqual(ca.attribute, cb.attribute, "\(ra.text) '\(ca.text)'")
            }
        }
        XCTAssertEqual(b.cursorColumn, a.cursorColumn)
        XCTAssertEqual(b.cursorRow - b.liveTopRow, a.cursorRow - a.liveTopRow)
        target.feed(text: "Z")
        XCTAssertTrue(live(target).rows.last?.text.hasSuffix("$ lsZ") == true, "the pen is plain again")
        XCTAssertFalse(target.contentSnapshot(region: .all).rows.contains { $0.text.contains("scrolled away") },
                       "no scrollback")
    }

    func testASmallerTerminalKeepsTheCursorRowAndCutsInsteadOfWrapping() {
        let source = terminal(cols: 20, rows: 6)
        source.feed(text: "one\r\ntwo\r\nthree\r\nfour\r\n0123456789abcdefghij\r\n$ ")
        let preview = ScreenPreview(live(source))
        let target = terminal(cols: 10, rows: 3)
        target.feed(byteArray: Array(preview.bytes(fittingRows: 3)))
        XCTAssertEqual(live(target).rows.map(\.text), ["four", "012345678j", "$ "])
        let snapshot = live(target)
        XCTAssertEqual(snapshot.cursorRow - snapshot.liveTopRow, 2)
        XCTAssertEqual(snapshot.cursorColumn, 2)
        target.feed(text: "\r\n123456789012")
        XCTAssertEqual(live(target).rows.suffix(2).map(\.text), ["1234567890", "12"], "autowrap is back on")
    }

    func testPreviewSurvivesTheRecordFile() throws {
        let source = terminal()
        source.feed(text: "\u{1b}[32mok\u{1b}[0m")
        let preview = ScreenPreview(live(source))
        let decoded = try JSONDecoder().decode(ScreenPreview.self, from: JSONEncoder().encode(preview))
        XCTAssertEqual(decoded, preview)
    }
}
