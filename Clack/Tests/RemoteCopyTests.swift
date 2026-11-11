import XCTest
@testable import Clack

// Remote copy (OSC 52): parsing the sequence (base64 as servers send it, reads, the size
// limit), and what each setting does with a copy. The clipboard is a stand-in.

@MainActor
final class FakeClipboard: ClipboardWriting {
    private(set) var written: [String] = []
    func write(_ text: String) { written.append(text) }
}

final class OSC52ParseTests: XCTestCase {
    private func payload(_ selection: String, _ data: String) -> [UInt8] { Array((selection + ";" + data).utf8) }
    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    func testWrite() {
        XCTAssertEqual(OSC52.parse(payload("c", b64("hello world"))), .write("hello world"))
        XCTAssertEqual(OSC52.parse(payload("", b64("x"))), .write("x"), "empty selection is the clipboard")
        XCTAssertEqual(OSC52.parse(payload("p", b64("primary"))), .write("primary"))
        XCTAssertEqual(OSC52.parse(payload("c", b64("日本語 🦆"))), .write("日本語 🦆"))
    }

    func testReadIsRecognisedSoItCanBeRefused() {
        XCTAssertEqual(OSC52.parse(payload("c", "?")), .read)
    }

    func testLenientBase64() {
        // "hello" is aGVsbG8= : without padding, with whitespace and line breaks, URL-safe.
        XCTAssertEqual(OSC52.parse(payload("c", "aGVsbG8")), .write("hello"))
        XCTAssertEqual(OSC52.parse(payload("c", "aGVs\nbG8=")), .write("hello"))
        XCTAssertEqual(OSC52.parse(payload("c", " aGVs bG8= ")), .write("hello"))
        let bytes = Data([0xfb, 0xff, 0xbf]).base64EncodedString()  // "+/+/"
        XCTAssertEqual(OSC52.decodeBase64(Array(bytes.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").utf8)), Data([0xfb, 0xff, 0xbf]))
    }

    func testInvalidInput() {
        XCTAssertEqual(OSC52.parse(Array("no separator".utf8)), .invalid)
        XCTAssertEqual(OSC52.parse(payload("c", "!!!not base64")), .invalid)
        XCTAssertEqual(OSC52.parse(payload("c", "a")), .invalid, "one leftover character can't be base64")
        XCTAssertEqual(OSC52.parse(payload("c", Data([0xff, 0xfe, 0x00]).base64EncodedString())), .invalid, "not UTF-8")
        XCTAssertEqual(OSC52.parse(payload("c", "")), .empty, "clear: the phone's clipboard is left alone")
    }

    func testSizeLimit() {
        let fits = String(repeating: "a", count: 1000)
        XCTAssertEqual(OSC52.parse(payload("c", b64(fits)), limit: 1000), .write(fits))
        let over = String(repeating: "a", count: 1001)
        if case .tooLarge(let bytes) = OSC52.parse(payload("c", b64(over)), limit: 1000) {
            XCTAssertGreaterThan(bytes, 1000)
        } else {
            XCTFail("over the limit")
        }
        // Far over: turned down from its length, before decoding.
        let huge = String(repeating: "QUFB", count: 50_000)
        XCTAssertEqual(OSC52.parse(payload("c", huge)), .tooLarge(bytes: 150_000))
        XCTAssertEqual(OSC52.limit, 100_000)
    }
}

@MainActor
final class RemoteCopyControllerTests: XCTestCase {
    private var clipboard: FakeClipboard!
    private var policy = RemoteCopyPolicy.ask

    override func setUp() async throws {
        clipboard = FakeClipboard()
        policy = .ask
    }

    private func make() -> RemoteCopyController {
        RemoteCopyController(clipboard: clipboard, policy: { [unowned self] in self.policy }, title: { "box" })
    }

    func testAskOffersAndWritesOnlyOnAllow() {
        let copy = make()
        copy.received(.write("git pull"))
        XCTAssertTrue(clipboard.written.isEmpty)
        XCTAssertEqual(copy.toast?.kind, .offer(text: "git pull"))
        XCTAssertEqual(copy.toast?.message, "box copied 8 characters")
        copy.allow()
        XCTAssertEqual(clipboard.written, ["git pull"])
        XCTAssertEqual(copy.toast?.kind, .copied)
        XCTAssertEqual(copy.toast?.message, "Copied 8 characters from box")
        copy.allow()
        XCTAssertEqual(clipboard.written.count, 1, "a confirmation can't be allowed again")
    }

    func testDismissedOfferIsNotWritten() {
        let copy = make()
        copy.received(.write("x"))
        copy.dismiss()
        XCTAssertNil(copy.toast)
        copy.allow()
        XCTAssertTrue(clipboard.written.isEmpty)
    }

    func testANewerOfferReplacesAndAnOldTimerLeavesItAlone() {
        let copy = make()
        copy.received(.write("first"))
        let old = copy.toast!.id
        copy.received(.write("second"))
        copy.dismiss(old)
        XCTAssertEqual(copy.toast?.kind, .offer(text: "second"), "the first one's time running out")
        copy.allow()
        XCTAssertEqual(clipboard.written, ["second"])
    }

    func testAlwaysWritesAtOnceWithANote() {
        policy = .always
        let copy = make()
        copy.received(.write("a"))
        XCTAssertEqual(clipboard.written, ["a"])
        XCTAssertEqual(copy.toast?.message, "Copied 1 character from box")
    }

    func testNeverIgnoresEverything() {
        policy = .never
        let copy = make()
        copy.received(.write("a"))
        copy.received(.tooLarge(bytes: 200_000))
        XCTAssertTrue(clipboard.written.isEmpty)
        XCTAssertNil(copy.toast)
    }

    func testReadsAreRefusedSilently() {
        for setting in RemoteCopyPolicy.allCases {
            policy = setting
            let copy = make()
            copy.received(.read)
            XCTAssertEqual(copy.refusedReads, 1)
            XCTAssertNil(copy.toast)
        }
        XCTAssertTrue(clipboard.written.isEmpty)
    }

    func testTooLargeSaysSoAndWritesNothing() {
        policy = .always
        let copy = make()
        copy.received(.tooLarge(bytes: 2_500_000))
        XCTAssertTrue(clipboard.written.isEmpty)
        XCTAssertEqual(copy.toast?.kind, .tooLarge)
        XCTAssertTrue(copy.toast!.message.hasPrefix("box tried to copy 2.5 MB"))
    }

    func testEmptyAndInvalidDoNothing() {
        let copy = make()
        copy.received(.empty)
        copy.received(.invalid)
        XCTAssertNil(copy.toast)
    }

    func testLinkCopiedNote() {
        let copy = make()
        copy.linkCopied()
        XCTAssertEqual(copy.toast?.message, "Link copied")
    }

    func testSettingDefaultsToAsk() {
        let suite = "remote-copy-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppSettings.remoteCopy(in: defaults), .ask)
        defaults.set("always", forKey: AppSettings.remoteCopyKey)
        XCTAssertEqual(AppSettings.remoteCopy(in: defaults), .always)
        defaults.set("bogus", forKey: AppSettings.remoteCopyKey)
        XCTAssertEqual(AppSettings.remoteCopy(in: defaults), .ask)
    }

    func testToastLifetimes() {
        XCTAssertEqual(RemoteCopyToast(kind: .offer(text: "x"), count: 1, source: "s").lifetime, 10)
        XCTAssertLessThan(RemoteCopyToast(kind: .copied, count: 1, source: "s").lifetime, 5)
    }
}
