import ClackTransport
import XCTest
@testable import Clack

// Tests for the design pass: palettes, the key row's logic, the hosts screen's data,
// the host editor's field handling, and the connecting steps.

final class PaletteContrastTests: XCTestCase {
    func testContrastFormula() {
        XCTAssertEqual(RGB(0xFFFFFF).contrast(with: RGB(0x000000)), 21, accuracy: 0.01)
        XCTAssertEqual(RGB(0x777777).contrast(with: RGB(0xFFFFFF)), 4.48, accuracy: 0.01)
        XCTAssertEqual(RGB(0x123456).contrast(with: RGB(0x123456)), 1, accuracy: 1e-9)
    }

    /// Every text/background pair the app draws meets WCAG AA (4.5:1 for body text;
    /// 3:1 for the session bar's status glyphs).
    func testTextPairsMeetAA() {
        for palette in Palette.all {
            for pair in palette.textPairs {
                let ratio = pair.fg.contrast(with: pair.bg)
                XCTAssertGreaterThanOrEqual(ratio, pair.minimum,
                    "palette \(palette.name): \(pair.name) \(pair.fg) on \(pair.bg) is \(String(format: "%.2f", ratio)):1")
            }
        }
    }

    /// Live, stalled and error read apart from each other and from the accent by hue
    /// (and every one of them also has its own shape or words in the UI).
    func testStatusColoursAreDistinct() {
        for palette in Palette.all {
            let named = [("accent", palette.accent), ("live", palette.live),
                         ("stalled", palette.stalled), ("error", palette.error)]
            for i in named.indices {
                for j in named.indices where j > i {
                    let distance = Self.hueDistance(named[i].1, named[j].1)
                    XCTAssertGreaterThanOrEqual(distance, 25,
                        "palette \(palette.name): \(named[i].0) and \(named[j].0) only \(Int(distance))° apart")
                }
            }
        }
    }

    func testLaunchArgumentPicksThePalette() {
        XCTAssertEqual(Palette.graphite.name, "a")
        XCTAssertEqual(Palette.slate.name, "b")
        XCTAssertNotEqual(Palette.graphite.accent, Palette.slate.accent)
    }

    static func hue(_ c: RGB) -> Double {
        let r = c.red, g = c.green, b = c.blue
        let maxC = max(r, g, b), minC = min(r, g, b), d = maxC - minC
        guard d > 0 else { return 0 }
        var h: Double
        if maxC == r { h = (g - b) / d } else if maxC == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60
        return h < 0 ? h + 360 : h
    }

    static func hueDistance(_ a: RGB, _ b: RGB) -> Double {
        let d = abs(hue(a) - hue(b))
        return min(d, 360 - d)
    }
}

final class ControlLatchTests: XCTestCase {
    func testTapIsOneShotAndAKeyUsesItUp() {
        var latch = ControlLatch()
        XCTAssertEqual(latch.state, .off)
        latch.tap(at: 10)
        XCTAssertEqual(latch.state, .oneShot)
        XCTAssertTrue(latch.isActive)
        latch.consumed()
        XCTAssertEqual(latch.state, .off)
        XCTAssertFalse(latch.isActive)
    }

    func testDoubleTapLocksUntilTappedAgain() {
        var latch = ControlLatch()
        latch.tap(at: 10)
        latch.tap(at: 10.2)
        XCTAssertEqual(latch.state, .locked)
        latch.consumed()
        latch.consumed()
        XCTAssertEqual(latch.state, .locked, "locked survives keys")
        latch.tap(at: 20)
        XCTAssertEqual(latch.state, .off)
    }

    func testSlowSecondTapTurnsItOff() {
        var latch = ControlLatch()
        latch.tap(at: 10)
        latch.tap(at: 10 + ControlLatch.doubleTapWindow + 0.01)
        XCTAssertEqual(latch.state, .off)
        // And the next tap starts over as a one-shot, not a lock.
        latch.tap(at: 10.5)
        XCTAssertEqual(latch.state, .oneShot)
    }

    func testConsumingWhenOffDoesNothingAndResetClears() {
        var latch = ControlLatch()
        latch.consumed()
        XCTAssertEqual(latch.state, .off)
        latch.tap(at: 1)
        latch.tap(at: 1.1)
        latch.reset()
        XCTAssertEqual(latch.state, .off)
    }

    @MainActor
    func testTerminalViewSendsControlCodesAndClearsOneShot() {
        let view = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200),
                                       font: Typeface.terminal(size: 13), options: .default)
        var states: [ControlLatch.State] = []
        view.onControlLatchChange = { states.append($0) }
        view.controlLatch.tap(at: 0)
        view.typeFromAccessory("c")
        XCTAssertEqual(view.controlLatch.state, .off)
        view.controlLatch.tap(at: 1)
        view.controlLatch.tap(at: 1.1)
        view.typeFromAccessory("a")
        view.typeFromAccessory("e")
        XCTAssertEqual(view.controlLatch.state, .locked)
        XCTAssertEqual(states, [.oneShot, .off, .oneShot, .locked])
        _ = view.updateUiClosed()
    }
}

final class KeyRepeatTests: XCTestCase {
    func testRepeatsStartAfterTheDelayThenFollowTheInterval() {
        let r = KeyRepeat(delay: 0.4, interval: 0.1)
        XCTAssertEqual(r.repeatsDue(heldFor: 0), 0)
        XCTAssertEqual(r.repeatsDue(heldFor: 0.399), 0)
        XCTAssertEqual(r.repeatsDue(heldFor: 0.4), 1)
        XCTAssertEqual(r.repeatsDue(heldFor: 0.499), 1)
        XCTAssertEqual(r.repeatsDue(heldFor: 0.5001), 2)
        XCTAssertEqual(r.repeatsDue(heldFor: 1.4001), 11)
    }

    func testTicksSendEachRepeatOnceAndFlagOnlyTheFirst() {
        var r = KeyRepeat(delay: 0.4, interval: 0.1)
        r.press(at: 100)
        XCTAssertTrue(r.isHeld)
        XCTAssertEqual(r.tick(at: 100.2).count, 0)
        let first = r.tick(at: 100.41)
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.includesFirst, "the first repeat gets the haptic")
        let again = r.tick(at: 100.42)
        XCTAssertEqual(again.count, 0)
        XCTAssertFalse(again.includesFirst)
        // A stalled frame catches up without flagging a first repeat again.
        let late = r.tick(at: 100.75)
        XCTAssertEqual(late.count, 3)
        XCTAssertFalse(late.includesFirst)
        r.release()
        XCTAssertFalse(r.isHeld)
        XCTAssertEqual(r.tick(at: 200).count, 0)
    }

    func testANewPressStartsOver() {
        var r = KeyRepeat(delay: 0.4, interval: 0.1)
        r.press(at: 0)
        _ = r.tick(at: 1)
        r.press(at: 5)
        XCTAssertEqual(r.tick(at: 5.2).count, 0)
        XCTAssertTrue(r.tick(at: 5.45).includesFirst)
    }
}

final class KeyRowLayoutTests: XCTestCase {
    private let symbols = KeyMapping.symbols.count

    private func assertTiles(_ layout: KeyRowLayout, width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let used = layout.slot * CGFloat(KeyAccessoryView.fixedKeyCount + layout.visibleSymbols) + 2 * layout.margin
        XCTAssertEqual(used, width, accuracy: 0.001, "slots fill the row exactly", file: file, line: line)
    }

    func testProMaxPortraitShowsThreeWholeSymbols() {
        let layout = KeyRowLayout.make(width: 440, fixedKeys: 8, symbolCount: symbols)
        XCTAssertEqual(layout.visibleSymbols, 3)
        XCTAssertEqual(layout.slot, 40, accuracy: 0.001)
        XCTAssertEqual(layout.stripWidth, 120, accuracy: 0.001)
        assertTiles(layout, width: 440)
    }

    func testNarrowPhonesKeepTwoSymbolsAndUsableKeys() {
        for width: CGFloat in [375, 393, 402] {
            let layout = KeyRowLayout.make(width: width, fixedKeys: 8, symbolCount: symbols)
            XCTAssertGreaterThanOrEqual(layout.visibleSymbols, 2, "width \(width)")
            XCTAssertGreaterThanOrEqual(layout.slot, 37.5, "width \(width)")
            assertTiles(layout, width: width)
        }
    }

    func testLandscapeGetsFullSizeKeysAndMoreSymbols() {
        let layout = KeyRowLayout.make(width: 832, fixedKeys: 8, symbolCount: symbols)
        XCTAssertGreaterThanOrEqual(layout.slot, 44)
        XCTAssertGreaterThanOrEqual(layout.visibleSymbols, 8)
        assertTiles(layout, width: 832)
    }

    func testEverythingFitsOnAWideScreenWithoutGiantKeys() {
        let layout = KeyRowLayout.make(width: 2000, fixedKeys: 8, symbolCount: symbols)
        XCTAssertEqual(layout.visibleSymbols, symbols)
        XCTAssertEqual(layout.slot, KeyRowLayout.maximumSlot)
        XCTAssertGreaterThan(layout.margin, 0)
        assertTiles(layout, width: 2000)
    }

    func testStripRestsOnWholeKeysWithinItsContent() {
        let layout = KeyRowLayout(slot: 40, visibleSymbols: 3, margin: 0)
        XCTAssertEqual(layout.restingOffset(proposed: 0, symbolCount: 27), 0)
        XCTAssertEqual(layout.restingOffset(proposed: 19, symbolCount: 27), 0)
        XCTAssertEqual(layout.restingOffset(proposed: 21, symbolCount: 27), 40)
        XCTAssertEqual(layout.restingOffset(proposed: 139, symbolCount: 27), 120)
        XCTAssertEqual(layout.restingOffset(proposed: -50, symbolCount: 27), 0, "bounce past the start")
        XCTAssertEqual(layout.restingOffset(proposed: 5000, symbolCount: 27), 960, "the last three keys, whole")
        for proposed in stride(from: CGFloat(0), through: 1000, by: 7) {
            let offset = layout.restingOffset(proposed: proposed, symbolCount: 27)
            XCTAssertEqual(offset.truncatingRemainder(dividingBy: 40), 0, accuracy: 1e-9)
        }
    }

    func testEverySymbolHasASpokenName() {
        for symbol in KeyMapping.symbols {
            XCTAssertNotEqual(KeyAccessoryView.spokenName(symbol), symbol, "VoiceOver name for \(symbol)")
        }
    }
}

final class HostAddressInputTests: XCTestCase {
    typealias Split = HostAddressInput.Split

    func testPlainHostnamesAreLeftAlone() {
        XCTAssertNil(HostAddressInput.split("server.example.net"))
        XCTAssertNil(HostAddressInput.split("10.0.0.1"))
        XCTAssertNil(HostAddressInput.split("fd00::1"), "a bare IPv6 address is not host:port")
        XCTAssertNil(HostAddressInput.split("host:22", includePort: false), "while typing, a colon may be half a port")
    }

    func testUserAtHostAndPorts() {
        XCTAssertEqual(HostAddressInput.split("deploy@build.example.net"),
                       Split(username: "deploy", hostname: "build.example.net", port: nil))
        XCTAssertEqual(HostAddressInput.split("admin@nas.local:2222"),
                       Split(username: "admin", hostname: "nas.local", port: 2222))
        XCTAssertEqual(HostAddressInput.split("nas.local:2222"), Split(username: nil, hostname: "nas.local", port: 2222))
        XCTAssertEqual(HostAddressInput.split("admin@[fd00::1]:2200"),
                       Split(username: "admin", hostname: "fd00::1", port: 2200))
        XCTAssertEqual(HostAddressInput.split("[fd00::1]"), Split(username: nil, hostname: "fd00::1", port: nil))
        XCTAssertEqual(HostAddressInput.split("  root@10.0.0.1 \n"), Split(username: "root", hostname: "10.0.0.1", port: nil))
        // An out-of-range port is still split out, so the Port field can say what's wrong.
        XCTAssertEqual(HostAddressInput.split("admin@nas.local:99999"),
                       Split(username: "admin", hostname: "nas.local", port: 99999))
    }

    func testTypingAnAtSplitsAtOnce() {
        XCTAssertEqual(HostAddressInput.split("deploy@", includePort: false), Split(username: "deploy", hostname: "", port: nil))
    }

    func testCopiedCommandsAndURLs() {
        XCTAssertEqual(HostAddressInput.split("ssh -p 2222 pi@raspberrypi.local"),
                       Split(username: "pi", hostname: "raspberrypi.local", port: 2222))
        XCTAssertEqual(HostAddressInput.split("ssh pi@raspberrypi.local -p 2222"),
                       Split(username: "pi", hostname: "raspberrypi.local", port: 2222))
        XCTAssertEqual(HostAddressInput.split("ssh://deploy@build.example.net:2200/"),
                       Split(username: "deploy", hostname: "build.example.net", port: 2200))
    }

    func testFieldChecks() {
        XCTAssertNotNil(HostAddressInput.hostnameProblem(""))
        XCTAssertNotNil(HostAddressInput.hostnameProblem("   "))
        XCTAssertNotNil(HostAddressInput.hostnameProblem("my host"))
        XCTAssertNil(HostAddressInput.hostnameProblem("nas.local"))
        for bad in ["", "0", "65536", "99999", "22a", "-1"] {
            XCTAssertNotNil(HostAddressInput.portProblem(bad), "port \(bad)")
        }
        for good in ["1", "22", " 2222 ", "65535"] {
            XCTAssertNil(HostAddressInput.portProblem(good), "port \(good)")
        }
        XCTAssertEqual(HostAddressInput.port(" 2222 "), 2222)
        XCTAssertNil(HostAddressInput.port("99999"))
        XCTAssertNotNil(HostAddressInput.usernameProblem(""))
        XCTAssertNotNil(HostAddressInput.usernameProblem("a b"))
        XCTAssertNil(HostAddressInput.usernameProblem("deploy"))
    }
}

@MainActor
final class HostActivityStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testMarksPersistAndReload() throws {
        let a = UUID(), b = UUID()
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HostActivityStore(directory: directory)
        XCTAssertNil(store.lastConnected(a))
        store.markConnected(a, at: when)
        store.markConnected(b, at: when.addingTimeInterval(60))
        store.markConnected(a, at: when.addingTimeInterval(120))

        let reloaded = HostActivityStore(directory: directory)
        XCTAssertEqual(reloaded.lastConnected(a), when.addingTimeInterval(120))
        XCTAssertEqual(reloaded.lastConnected(b), when.addingTimeInterval(60))
        // Its own file: the hosts file and HostProfile are untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("host-activity.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("hosts.json").path))
    }

    func testForgetAndPrune() {
        let a = UUID(), b = UUID(), c = UUID()
        let store = HostActivityStore(directory: directory)
        for id in [a, b, c] { store.markConnected(id) }
        store.forget(b)
        store.prune(keeping: [a])
        let reloaded = HostActivityStore(directory: directory)
        XCTAssertNotNil(reloaded.lastConnected(a))
        XCTAssertNil(reloaded.lastConnected(b))
        XCTAssertNil(reloaded.lastConnected(c))
    }

    func testDescriptions() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        XCTAssertEqual(LastConnectedText.describe(nil, now: now, calendar: calendar), "Never connected")
        XCTAssertEqual(LastConnectedText.describe(now.addingTimeInterval(-20), now: now, calendar: calendar), "Just now")
        XCTAssertEqual(LastConnectedText.describe(now.addingTimeInterval(-4 * 60), now: now, calendar: calendar), "4 min ago")
        XCTAssertEqual(LastConnectedText.describe(now.addingTimeInterval(-2 * 3600), now: now, calendar: calendar), "2 h ago")
        XCTAssertEqual(LastConnectedText.describe(now.addingTimeInterval(-10 * 3600), now: now, calendar: calendar), "Yesterday")
        XCTAssertEqual(LastConnectedText.describe(now.addingTimeInterval(-3 * 86400), now: now, calendar: calendar), "3 days ago")
    }

    func testDuplicateGoesRightAfterTheOriginalWithAFreshName() throws {
        let hosts = HostStore(directory: directory)
        let a = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let b = HostProfile(name: "b", hostname: "b", username: "u", auth: .password)
        try hosts.save(a)
        try hosts.save(b)
        var copy = a
        copy.id = UUID()
        copy.name = HostListView.copyName(for: a.name, taken: Set(hosts.hosts.map(\.name)))
        try hosts.insert(copy, after: a.id)
        XCTAssertEqual(hosts.hosts.map(\.name), ["a", "a copy", "b"])
        XCTAssertEqual(HostListView.copyName(for: "a", taken: ["a", "a copy"]), "a copy 2")
        XCTAssertEqual(HostListView.copyName(for: "a", taken: ["a", "a copy", "a copy 2"]), "a copy 3")
    }
}

@MainActor
final class ConnectStepTests: XCTestCase {
    /// The connector reports connecting, then the host key check, then sign-in once
    /// the key is accepted; a rejected key never reaches sign-in.
    func testStepsFollowTheHostKeyCheck() async throws {
        for accept in [true, false] {
            let key = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:test")
            let connect: CarrierConnect = { _, _, _, _, validate in
                guard await validate(key, nil) else { throw TransportError.hostKeyRejected }
                return ScriptedTransport()
            }
            let host = HostProfile(name: "a", hostname: "a.example.net", username: "u", auth: .password)
            let connector = HostConnector(
                credentials: InMemoryCredentials(passwords: [host.id: "p"]),
                knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)),
                carriers: CarrierConnectors(ssh: connect, mosh: connect), canSaveSecrets: false,
                askHostKey: { _ in accept }, askSecret: { _ in nil })
            var steps: [ConnectStep] = []
            connector.onStep = { steps.append($0) }
            _ = try? await connector.connect(host, size: TerminalSize(cols: 80, rows: 24))
            XCTAssertEqual(steps, accept ? [.connecting, .verifyingHostKey, .authenticating]
                                         : [.connecting, .verifyingHostKey])
        }
    }

    func testStepWordsNameTheCarrier() {
        XCTAssertTrue(ConnectStep.authenticating.title(carrier: "mosh").contains("mosh-server"))
        XCTAssertFalse(ConnectStep.authenticating.title(carrier: "ssh").contains("mosh"))
    }

    func testRunDurationText() {
        XCTAssertEqual(LinkHealth.duration(42), "42 s")
        XCTAssertEqual(LinkHealth.duration(125), "2 min 05 s")
        XCTAssertEqual(LinkHealth.duration(3780), "1 h 03 min")
    }
}

/// The bundled terminal font is registered and lines up with SwiftTerm's grid, which the
/// prediction overlay recomputes.
@MainActor
final class TerminalFontTests: XCTestCase {
    func testBundledFontsAreRegistered() {
        for weight in [Typeface.Weight.regular, .medium, .semibold, .bold] {
            XCTAssertNotNil(UIFont(name: Typeface.monoName(weight), size: 13), Typeface.monoName(weight))
        }
        XCTAssertEqual(Typeface.terminal(size: 13).fontName, "JetBrainsMonoNL-Regular")
        // SwiftTerm derives bold and italic from the descriptor: they must be the family's own faces.
        let fonts = TerminalCellStyle.Fonts(base: Typeface.terminal(size: 13))
        XCTAssertEqual(fonts.bold.fontName, "JetBrainsMonoNL-Bold")
        XCTAssertEqual(fonts.italic.fontName, "JetBrainsMonoNL-Italic")
        XCTAssertEqual(fonts.boldItalic.fontName, "JetBrainsMonoNL-BoldItalic")
    }

    func testMetricsMatchSwiftTermWithTheBundledFont() {
        for size: CGFloat in [13, 21] {
            let font = Typeface.terminal(size: size)
            let frame = CGRect(x: 0, y: 0, width: 393, height: 517)
            let view = SessionTerminalView(frame: frame, font: font, options: .default)
            let m = TerminalCellMetrics.measure(font: font, lineSpacing: view.lineSpacing, scale: UIScreen.main.scale)
            let grid = m.grid(fitting: frame.size)
            XCTAssertEqual(view.terminalDimensions.cols, grid.cols, "font \(size)")
            XCTAssertEqual(view.terminalDimensions.rows, grid.rows, "font \(size)")
            XCTAssertEqual(view.caretFrame.height, m.cellHeight, accuracy: 1e-9)
            XCTAssertEqual(view.caretFrame.width, m.cellWidth, accuracy: 1e-9)
            _ = view.updateUiClosed()
        }
    }
}
