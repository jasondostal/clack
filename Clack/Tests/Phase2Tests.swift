import ClackTransport
import Combine
import SwiftUI
import XCTest
@testable import Clack

// Tests for design phase 2: the prediction indicator, the terminal text size, the
// terminal colour schemes, paste and link handling, and the observable theme.

final class PredictionIndicatorTests: XCTestCase {
    func testOffWhenTheSettingIsNever() {
        var indicator = PredictionIndicator()
        XCTAssertEqual(indicator.state(mode: .never, at: 0), .off)
        indicator.overlayShown(at: 1)
        XCTAssertEqual(indicator.state(mode: .never, at: 1), .off, "never wins even with something on screen")
    }

    func testArmedUntilSomethingIsPredicted() {
        let indicator = PredictionIndicator()
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 0), .armed)
        XCTAssertEqual(indicator.state(mode: .always, at: 100), .armed)
        XCTAssertNil(indicator.nextChange(after: 0))
    }

    func testCoveringWhileShownAndForTheHoldAfter() {
        var indicator = PredictionIndicator()
        indicator.overlayShown(at: 10)
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 10), .covering)
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 60), .covering, "stays covering while shown, however long")
        XCTAssertNil(indicator.nextChange(after: 60), "no timer while shown")
        indicator.overlayHidden(at: 61)
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 61.5), .covering, "held for a second after")
        XCTAssertEqual(indicator.nextChange(after: 61.5)!, 61 + PredictionIndicator.hold, accuracy: 1e-9)
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 61 + PredictionIndicator.hold), .armed)
        XCTAssertNil(indicator.nextChange(after: 63))
    }

    func testFastTypingKeepsItSteady() {
        var indicator = PredictionIndicator()
        // Shown and confirmed every 150 ms: never drops back to armed in between.
        var time = 0.0
        for _ in 0..<20 {
            indicator.overlayShown(at: time)
            indicator.overlayHidden(at: time + 0.05)
            XCTAssertEqual(indicator.state(mode: .always, at: time + 0.14), .covering)
            time += 0.15
        }
    }

    func testHideWithoutShowDoesNotStartTheHold() {
        var indicator = PredictionIndicator()
        indicator.overlayHidden(at: 5)
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 5), .armed)
        indicator.overlayShown(at: 6)
        indicator.reset()
        XCTAssertEqual(indicator.state(mode: .adaptive, at: 6), .armed)
    }

    @MainActor
    func testSessionPublishesTransitionsAndDropsBackAfterTheHold() async throws {
        var now = 100.0
        let session = TerminalSession(title: "t", predictionMode: .adaptive) { _ in DemoTransport(size: TerminalSize(cols: 80, rows: 24)) }
        session.clock = { now }
        XCTAssertEqual(session.predictionActivity, .armed)
        session.predictionOverlay(visible: true)
        XCTAssertEqual(session.predictionActivity, .covering)
        session.setPredictionMode(.never)
        XCTAssertEqual(session.predictionActivity, .off)
        session.setPredictionMode(.always)
        XCTAssertEqual(session.predictionActivity, .covering, "still on screen")
        now += 0.2
        session.predictionOverlay(visible: false)
        XCTAssertEqual(session.predictionActivity, .covering)
        // The hold timer re-evaluates on its own; move the clock past it first.
        now += PredictionIndicator.hold
        try await Task.sleep(nanoseconds: UInt64((PredictionIndicator.hold + 0.2) * 1_000_000_000))
        XCTAssertEqual(session.predictionActivity, .armed)
    }

    func testSpokenStates() {
        XCTAssertEqual(PredictionIndicator.State.covering.spoken, "showing predicted typing")
        XCTAssertNotEqual(PredictionIndicator.State.armed.spoken, PredictionIndicator.State.off.spoken)
    }
}

final class TerminalFontSizeTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "clack.tests.fontsize"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testClampsToWholePointsInRange() {
        XCTAssertEqual(TerminalFontSize.clamp(13.4), 13)
        XCTAssertEqual(TerminalFontSize.clamp(13.6), 14)
        XCTAssertEqual(TerminalFontSize.clamp(2), TerminalFontSize.minimum)
        XCTAssertEqual(TerminalFontSize.clamp(400), TerminalFontSize.maximum)
        XCTAssertEqual(TerminalFontSize.clamp(.nan), TerminalFontSize.standard)
        XCTAssertEqual(TerminalFontSize.clamp(.infinity), TerminalFontSize.standard)
    }

    func testPinchScalesFromTheStartingSize() {
        XCTAssertEqual(TerminalFontSize.pinched(from: 13, scale: 1), 13)
        XCTAssertEqual(TerminalFontSize.pinched(from: 13, scale: 1.5), 20)
        XCTAssertEqual(TerminalFontSize.pinched(from: 13, scale: 0.5), 9, "6.5 clamps to the minimum")
        XCTAssertEqual(TerminalFontSize.pinched(from: 20, scale: 10), TerminalFontSize.maximum)
        XCTAssertEqual(TerminalFontSize.pinched(from: 13, scale: 0), 13, "a degenerate scale keeps the size")
    }

    func testSavedSizePersistsAndIsClampedOnTheWayInAndOut() {
        XCTAssertEqual(TerminalFontSize.saved(in: defaults), TerminalFontSize.standard, "unset: standard")
        TerminalFontSize.save(17.3, in: defaults)
        XCTAssertEqual(defaults.double(forKey: TerminalFontSize.key), 17)
        XCTAssertEqual(TerminalFontSize.saved(in: defaults), 17)
        defaults.set(99.0, forKey: TerminalFontSize.key)
        XCTAssertEqual(TerminalFontSize.saved(in: defaults), TerminalFontSize.maximum, "a bad saved value is clamped")
    }

    func testCellGridShrinksAsTheFontGrows() {
        let size = CGSize(width: 434, height: 600)
        var last = Int.max
        for points in stride(from: TerminalFontSize.minimum, through: TerminalFontSize.maximum, by: 1) {
            let metrics = TerminalCellMetrics.measure(font: Typeface.terminal(size: points), scale: 3)
            let cols = metrics.grid(fitting: size).cols
            XCTAssertLessThanOrEqual(cols, last, "\(points) pt")
            last = cols
        }
        XCTAssertGreaterThanOrEqual(last, 20, "the largest size still fits 20 columns on a phone")
    }
}

final class TerminalSchemeTests: XCTestCase {
    private let schemes: [(String, TerminalScheme)] = [("graphite", .graphite), ("slate", .slate)]

    func testSixteenColours() {
        for (_, scheme) in schemes { XCTAssertEqual(scheme.ansi.count, 16) }
    }

    /// Every colour used as text (all but ANSI black) reaches 4.5:1 on the background.
    func testColoursAreLegibleAsTextOnTheBackground() {
        for (name, scheme) in schemes {
            for index in 1..<16 {
                let ratio = scheme.ansi[index].contrast(with: scheme.background)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) \(TerminalScheme.name(index)) \(scheme.ansi[index]): \(ratio)")
            }
            XCTAssertGreaterThanOrEqual(scheme.foreground.contrast(with: scheme.background), 12, name)
        }
    }

    /// ANSI black is a background colour: it must still show against the screen, and
    /// black text on white (status lines, inverse) must read.
    func testBlackIsVisibleAsABackgroundAndReadableOnWhite() {
        for (name, scheme) in schemes {
            XCTAssertGreaterThanOrEqual(scheme.ansi[0].contrast(with: scheme.background), 1.25, name)
            XCTAssertGreaterThanOrEqual(scheme.ansi[0].contrast(with: scheme.ansi[7]), 4.5, name)
            XCTAssertGreaterThanOrEqual(scheme.background.contrast(with: scheme.foreground), 4.5, "inverse video, \(name)")
        }
    }

    func testCursorAndSelectionKeepTextReadable() {
        for (name, scheme) in schemes {
            XCTAssertGreaterThanOrEqual(scheme.cursorText.contrast(with: scheme.cursor), 4.5, name)
            XCTAssertGreaterThanOrEqual(scheme.foreground.contrast(with: scheme.selection), 4.5, name)
            XCTAssertGreaterThanOrEqual(scheme.selection.contrast(with: scheme.background), 1.5, "selection shows, \(name)")
        }
    }

    /// Red is red: each colour's hue stays in its name's band, normal and bright.
    func testColoursKeepTheirHue() {
        let bands: [Int: ClosedRange<Double>] = [
            1: 345...375, 2: 80...150, 3: 35...60, 4: 195...235, 5: 280...330, 6: 160...200,
        ]
        for (name, scheme) in schemes {
            for (index, band) in bands {
                for colour in [scheme.ansi[index], scheme.ansi[index + 8]] {
                    var hue = colour.hueAndSaturation.hue
                    if hue < 30 { hue += 360 }
                    XCTAssertTrue(band.contains(hue), "\(name) \(TerminalScheme.name(index)) \(colour) hue \(hue)")
                    XCTAssertGreaterThan(colour.hueAndSaturation.saturation, 0.2, "\(name) \(colour) is a colour, not a grey")
                }
            }
            // Brights are brighter than their normals.
            for index in 0..<8 {
                XCTAssertGreaterThan(scheme.ansi[index + 8].luminance, scheme.ansi[index].luminance,
                                     "\(name) bright \(TerminalScheme.names[index])")
            }
        }
    }

    func testGraphiteIsWarmAndSlateCool() {
        let warm = TerminalScheme.graphite, cool = TerminalScheme.slate
        XCTAssertGreaterThan(warm.background.red, warm.background.blue)
        XCTAssertGreaterThan(warm.foreground.red, warm.foreground.blue)
        XCTAssertGreaterThan(cool.background.blue, cool.background.red)
        XCTAssertGreaterThan(cool.foreground.blue, cool.foreground.red)
        XCTAssertEqual(Palette.graphite.terminal, .graphite)
        XCTAssertEqual(Palette.slate.terminal, .slate)
    }

    func testCursorIsTheThemeAccent() {
        XCTAssertEqual(Palette.graphite.terminal.cursor, Palette.graphite.accent)
        XCTAssertEqual(Palette.slate.terminal.cursor, Palette.slate.accent)
    }

    func testSwiftTermColourConversion() {
        let colour = RGB(0xFF8001).terminalColor
        XCTAssertEqual(colour.red, 0xFFFF)
        XCTAssertEqual(colour.green, 0x8080)
        XCTAssertEqual(colour.blue, 0x0101)
    }
}

final class PasteGuardTests: XCTestCase {
    func testOnlyTextWithALineBreakAsks() {
        XCTAssertFalse(PasteGuard.needsConfirmation(""))
        XCTAssertFalse(PasteGuard.needsConfirmation("ls -la | grep src"))
        XCTAssertTrue(PasteGuard.needsConfirmation("rm -rf build\n"), "a trailing newline runs it")
        XCTAssertTrue(PasteGuard.needsConfirmation("a\r\nb"))
        XCTAssertTrue(PasteGuard.needsConfirmation("a\rb"))
        XCTAssertTrue(PasteGuard.needsConfirmation("one\ntwo\nthree"))
    }

    func testComposerRemovesOnlyTrailingLineBreaksThenRechecks() {
        let command = "  printf '%s' café  "
        for ending in ["", "\n", "\r\n", "\r\r\n\n", "\u{2028}"] {
            let result = PasteGuard.removingFinalReturns(command + ending)
            XCTAssertEqual(result, command)
            XCTAssertFalse(PasteGuard.needsConfirmation(result))
        }
        let body = "\n  first\r\nsecond"
        let result = PasteGuard.removingFinalReturns(body + "\n\n")
        XCTAssertEqual(result, body)
        XCTAssertTrue(PasteGuard.needsConfirmation(result))
        XCTAssertEqual(PasteGuard.removingFinalReturns("\r\n\n"), "")
    }

    func testLinesAndSummary() {
        XCTAssertEqual(PasteGuard.lines("a\nb\n"), ["a", "b"])
        XCTAssertEqual(PasteGuard.lines("a\r\nb\rc"), ["a", "b", "c"])
        XCTAssertEqual(PasteGuard.lines("\n"), [""])
        XCTAssertEqual(PasteGuard.summary("ab\ncd"), "2 lines, 5 characters")
        XCTAssertEqual(PasteGuard.summary("x"), "1 line, 1 character")
    }

    func testPreviewIsCappedWithACount() {
        let text = (1...10).map { "line \($0)" }.joined(separator: "\n")
        let preview = PasteGuard.preview(text, limit: 3)
        XCTAssertEqual(preview, ["line 1", "line 2", "line 3", "… and 7 more lines"])
        XCTAssertEqual(PasteGuard.preview("a\n\nb"), ["a", " ", "b"], "blank lines stay visible")
    }
}

final class LinkDetectorTests: XCTestCase {
    private func cells(_ text: String) -> [String] { text.map { String($0) } }

    func testOpensOnlyWebAndMailLinks() {
        XCTAssertEqual(LinkDetector.openableURL("https://example.com/a?b=c")?.host, "example.com")
        XCTAssertNotNil(LinkDetector.openableURL("http://10.0.0.1:8080/"))
        XCTAssertNotNil(LinkDetector.openableURL("mailto:ops@example.com"))
        XCTAssertNil(LinkDetector.openableURL("javascript:alert(1)"))
        XCTAssertNil(LinkDetector.openableURL("file:///etc/passwd"))
        XCTAssertNil(LinkDetector.openableURL("ssh://host"))
        XCTAssertNil(LinkDetector.openableURL("https://"))
        XCTAssertNil(LinkDetector.openableURL("/usr/local/bin"))
    }

    func testFindsTheURLUnderTheTappedColumn() {
        let row = cells("see https://example.com/docs for more")
        XCTAssertEqual(LinkDetector.url(inCells: row, at: 4)?.absoluteString, "https://example.com/docs")
        XCTAssertEqual(LinkDetector.url(inCells: row, at: 20)?.absoluteString, "https://example.com/docs")
        XCTAssertNil(LinkDetector.url(inCells: row, at: 1), "before it")
        XCTAssertNil(LinkDetector.url(inCells: row, at: 30), "after it")
        XCTAssertNil(LinkDetector.url(inCells: row, at: 99))
    }

    func testBareDomainsAreNotLinks() {
        XCTAssertNil(LinkDetector.url(inCells: cells("ping example.com"), at: 8))
    }

    func testWideCharactersBeforeTheLink() {
        // 日本 take two columns each: the second half of each is an empty cell.
        let row = ["日", "", "本", "", " "] + cells("https://example.jp")
        XCTAssertEqual(LinkDetector.url(inCells: row, at: 6)?.host, "example.jp")
        XCTAssertNil(LinkDetector.url(inCells: row, at: 1))
    }
}

@MainActor
final class ThemeStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "clack.tests.theme"
    private var bag: Set<AnyCancellable> = []

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        Palette.selected = nil
        bag.removeAll()
    }

    func testStartsFromTheSavedTheme() {
        XCTAssertEqual(ThemeStore(defaults: defaults).palette, .graphite, "unset: graphite")
        defaults.set("b", forKey: AppSettings.paletteKey)
        XCTAssertEqual(ThemeStore(defaults: defaults).palette, .slate)
    }

    func testSelectingPublishesSavesAndUpdatesUIKitReaders() {
        let store = ThemeStore(defaults: defaults)
        var published: [Palette] = []
        store.$palette.dropFirst().sink { published.append($0) }.store(in: &bag)
        store.select(.slate)
        XCTAssertEqual(store.palette, .slate)
        XCTAssertEqual(published, [.slate], "observers hear the change (views redraw in place)")
        XCTAssertEqual(defaults.string(forKey: AppSettings.paletteKey), "b")
        XCTAssertEqual(Palette.current, .slate, "UIKit views built afterwards get it too")
        store.select(.slate)
        XCTAssertEqual(published, [.slate], "picking the same theme again changes nothing")
        store.select(.graphite)
        XCTAssertEqual(published, [.slate, .graphite])
        XCTAssertEqual(Palette.current, .graphite)
    }

    func testEnvironmentDefaultFollowsTheSelection() {
        let store = ThemeStore(defaults: defaults)
        store.select(.slate)
        XCTAssertEqual(EnvironmentValuesProbe.palette, .slate)
    }
}

/// Reads the environment's default palette (what a view outside the app root sees).
private enum EnvironmentValuesProbe {
    static var palette: Palette {
        SwiftUI.EnvironmentValues().palette
    }
}

final class KeyRowVariantTests: XCTestCase {
    /// Without the hide key the 440 pt portrait row gets HIG-size keys and keeps three symbols.
    func testKeyboardKeyInTheBarGives44PointKeysWithThreeSymbols() {
        let layout = KeyRowLayout.make(width: 440, fixedKeys: 7, symbolCount: KeyMapping.symbols.count)
        XCTAssertEqual(layout.slot, 44, accuracy: 0.001)
        XCTAssertEqual(layout.visibleSymbols, 3)
    }
}
