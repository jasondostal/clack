import ClackTransport
import SwiftTerm
import UIKit
import XCTest
@testable import Clack

private func prediction(_ text: String = "a", row: Int = 0, col: Int = 0, after: Int, resizes: Int = 0,
                        cursor: Bool = true, flagged: Bool = false) -> EchoPrediction {
    let cells = text.enumerated().map {
        EchoPrediction.Cell(row: row, col: col + $0.offset, text: String($0.element), flagged: flagged)
    }
    return EchoPrediction(cells: cells,
                          cursor: cursor ? EchoPrediction.Position(row: row, col: col + text.count) : nil,
                          afterOutput: after, afterResizes: resizes)
}

final class PredictionGateTests: XCTestCase {
    private func visible(_ gate: PredictionGate, scrolledBack: Bool = false, cols: Int = 80, rows: Int = 24) -> String? {
        gate.visible(scrolledBack: scrolledBack, cols: cols, rows: rows).map { $0.cells.map(\.text).joined() }
    }

    func testOverlayForTheCurrentScreenShowsOnceDrawn() {
        var gate = PredictionGate()
        gate.received(prediction("ab", after: 0))
        XCTAssertEqual(visible(gate), "ab", "nothing fed yet: valid for what is on screen")
    }

    func testOverlayArrivingBeforeItsOutputWaitsForTheOutputToBeDrawn() {
        var gate = PredictionGate()
        gate.received(prediction("a", after: 0))
        gate.received(prediction("ab", after: 2))
        XCTAssertEqual(visible(gate), "a", "keeps the previous one")
        gate.outputFed()
        gate.frameRendered()
        XCTAssertNil(visible(gate), "one output is not enough, and the previous one was for the screen before it")
        gate.outputFed()
        XCTAssertFalse(gate.isSettled)
        XCTAssertNil(visible(gate), "fed but not drawn yet")
        gate.frameRendered()
        XCTAssertEqual(visible(gate), "ab")
    }

    func testOutputArrivingBeforeItsOverlay() {
        var gate = PredictionGate()
        gate.outputFed()
        gate.outputFed()
        gate.frameRendered()
        gate.received(prediction("x", after: 2))
        XCTAssertEqual(visible(gate), "x")
        gate.received(prediction("old", after: 1))
        XCTAssertNil(visible(gate), "received last = newest, but it was made for an earlier screen")
    }

    /// An overlay is for exactly one screen: once a later output has been drawn, it is
    /// not drawn again, even before the overlay for that later screen has arrived.
    func testOverlayIsNeverDrawnOverALaterScreen() {
        var gate = PredictionGate()
        gate.received(prediction("ab", after: 0))
        XCTAssertEqual(visible(gate), "ab")
        gate.outputFed()
        XCTAssertEqual(visible(gate), "ab", "the next screen is fed but not drawn: what is on screen is still screen 0")
        gate.frameRendered()
        XCTAssertNil(visible(gate), "screen 1 is drawn and its overlay has not arrived")
        gate.received(prediction("abc", after: 1))
        XCTAssertEqual(visible(gate), "abc")
        gate.outputFed()
        gate.frameRendered()
        XCTAssertNil(visible(gate))
        gate.received(prediction("abcd", after: 3))
        XCTAssertNil(visible(gate), "made for a screen not drawn yet")
        gate.outputFed(); gate.frameRendered()
        XCTAssertEqual(visible(gate), "abcd")
    }

    func testNewestValidOneWinsAndOlderPendingAreSuperseded() {
        var gate = PredictionGate()
        gate.received(prediction("a", after: 1))
        gate.received(prediction("ab", after: 2))
        gate.received(prediction("abc", after: 3))
        gate.outputFed(); gate.outputFed()
        gate.frameRendered()
        XCTAssertEqual(visible(gate), "ab", "the newest whose output has been drawn")
        XCTAssertEqual(gate.pending.count, 1, "a is gone, abc still waits")
        gate.outputFed()
        gate.frameRendered()
        XCTAssertEqual(visible(gate), "abc")
        XCTAssertTrue(gate.pending.isEmpty)
    }

    func testEmptyOverlayClears() {
        var gate = PredictionGate()
        gate.received(prediction("ab", after: 0))
        XCTAssertEqual(visible(gate), "ab")
        gate.outputFed()
        gate.received(EchoPrediction(cells: [], cursor: nil, afterOutput: 1, afterResizes: 0))
        XCTAssertEqual(visible(gate), "ab", "the echo that replaces it is not drawn yet")
        gate.frameRendered()
        XCTAssertNil(visible(gate))
    }

    func testHiddenWhileScrolledBack() {
        var gate = PredictionGate()
        gate.received(prediction("ab", after: 0))
        XCTAssertNil(visible(gate, scrolledBack: true))
        XCTAssertEqual(visible(gate, scrolledBack: false), "ab", "and back when at the bottom again")
    }

    func testResizeHidesUntilAnOverlayMadeAfterIt() {
        var gate = PredictionGate()
        gate.resizeSent()
        gate.received(prediction("ab", after: 0, resizes: 1))
        XCTAssertEqual(visible(gate), "ab")
        gate.resizeSent()
        XCTAssertNil(visible(gate), "laid out for the old size")
        gate.received(prediction("abc", after: 0, resizes: 1))
        XCTAssertNil(visible(gate), "made before the transport took the resize")
        gate.received(prediction("abcd", after: 0, resizes: 2))
        XCTAssertEqual(visible(gate), "abcd")
    }

    func testAnythingOutsideTheScreenHidesTheWholeOverlay() {
        var gate = PredictionGate()
        gate.received(prediction("ab", row: 3, col: 78, after: 0, cursor: false))
        XCTAssertEqual(visible(gate, cols: 80, rows: 24), "ab")
        XCTAssertNil(visible(gate, cols: 79, rows: 24))
        XCTAssertNil(visible(gate, cols: 80, rows: 3))
        gate.received(prediction("ab", row: 3, col: 78, after: 0, cursor: true))
        XCTAssertNil(visible(gate, cols: 80, rows: 24), "cursor past the last column")
    }

    func testResetStartsOver() {
        var gate = PredictionGate()
        gate.outputFed(); gate.frameRendered(); gate.resizeSent()
        gate.received(prediction("ab", after: 1, resizes: 1))
        gate.reset()
        XCTAssertEqual(gate, PredictionGate())
        XCTAssertNil(visible(gate))
    }
}

@MainActor
final class PredictionGeometryTests: XCTestCase {
    private let metrics = TerminalCellMetrics(cellWidth: 7.8, cellHeight: 16, baselineOffset: 4)

    func testCellRects() {
        XCTAssertEqual(metrics.cellRect(row: 0, col: 0), CGRect(x: 0, y: 0, width: 7.8, height: 16))
        XCTAssertEqual(metrics.cellRect(row: 2, col: 5), CGRect(x: 39, y: 32, width: 7.8, height: 16))
        // A wide glyph covers two cells.
        let wide = metrics.cellRect(row: 1, col: 10, width: 2)
        XCTAssertEqual(wide.minX, 78, accuracy: 1e-9)
        XCTAssertEqual(wide.width, 15.6, accuracy: 1e-9)
        // The last column of an 80-column screen ends exactly at the screen's edge.
        let last = metrics.cellRect(row: 23, col: 79)
        let screen = metrics.screenSize(cols: 80, rows: 24)
        XCTAssertEqual(last.maxX, screen.width, accuracy: 1e-9)
        XCTAssertEqual(last.maxY, screen.height, accuracy: 1e-9)
        // A wide glyph in the last two columns too.
        XCTAssertEqual(metrics.cellRect(row: 0, col: 78, width: 2).maxX, screen.width, accuracy: 1e-9)
        XCTAssertEqual(metrics.baselineY(row: 0), 12)
        XCTAssertEqual(metrics.baselineY(row: 3), 60)
        XCTAssertTrue(metrics.grid(fitting: CGSize(width: 400, height: 300)) == (51, 18))
    }

    func testMeasuredMetricsSitOnThePixelGrid() {
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for scale: CGFloat in [2, 3] {
            let m = TerminalCellMetrics.measure(font: font, scale: scale)
            XCTAssertEqual((m.cellWidth * scale).rounded(), m.cellWidth * scale, accuracy: 1e-9)
            XCTAssertEqual((m.cellHeight * scale).rounded(), m.cellHeight * scale, accuracy: 1e-9)
            XCTAssertGreaterThan(m.baselineOffset, 0)
            XCTAssertLessThan(m.baselineOffset, m.cellHeight / 2)
        }
    }

    /// The recomputed grid matches what SwiftTerm itself makes of the same font and frame.
    func testMetricsMatchSwiftTerm() {
        for size: CGFloat in [13, 21] {
            let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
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

/// SwiftTerm's `Attribute` has no public initializer: get one from a headless terminal.
private final class NullDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

private func attribute(sgr: String) -> Attribute {
    let delegate = NullDelegate()
    let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 4, rows: 2, scrollback: 0))
    terminal.feed(text: "\u{1b}[\(sgr)mX")
    return terminal.contentSnapshot(region: .viewport).rows[0].cells[0].attribute
}

@MainActor
final class PredictionPaintTests: XCTestCase {
    private let metrics = TerminalCellMetrics(cellWidth: 8, cellHeight: 16, baselineOffset: 4)
    private let base = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    private func style() -> TerminalCellStyle {
        let palette = (0..<256).map { UIColor(white: CGFloat($0) / 255, alpha: 1) }
        return TerminalCellStyle(fonts: .init(base: base), palette: palette,
                                 defaultForeground: .white, defaultBackground: .black)
    }

    private func cell(_ text: String, sgr: String = "0", width: Int = 1) -> TerminalCellSnapshot {
        TerminalCellSnapshot(text: text, width: width, attribute: attribute(sgr: sgr))
    }

    func testCellsTakeTheirLeftNeighboursAttributes() {
        // Row 0: "$" in bold ANSI red (1), then blanks. Row 1 starts with inverse.
        let screen = [
            [cell("$", sgr: "1;31"), cell(""), cell("")],
            [cell("x", sgr: "7"), cell("")],
        ]
        let p = EchoPrediction(cells: [.init(row: 0, col: 1, text: "l", flagged: true),
                                       .init(row: 0, col: 2, text: "s", flagged: false),
                                       .init(row: 1, col: 0, text: "q", flagged: false)],
                               cursor: nil, afterOutput: 0, afterResizes: 0)
        let paint = PredictionPaint.make(p, screen: screen, metrics: metrics, style: style(),
                                         caretColor: .green, caretTextColor: .black, focused: true)
        XCTAssertEqual(paint.cells.count, 3)
        let l = paint.cells[0]
        XCTAssertEqual(l.rect, CGRect(x: 8, y: 0, width: 8, height: 16))
        XCTAssertEqual(l.baselineY, 12)
        XCTAssertTrue(l.underline)
        XCTAssertTrue(l.font.fontDescriptor.symbolicTraits.contains(.traitBold), "bold from the left")
        XCTAssertEqual(l.foreground, style().palette[9], "bold ANSI 1 draws as bright 9")
        XCTAssertEqual(paint.cells[1].foreground, .white, "default attributes from a blank cell")
        XCTAssertFalse(paint.cells[1].underline)
        // Column 0 has no left neighbour: its own attributes (inverse: fg/bg swapped).
        XCTAssertEqual(paint.cells[2].foreground, .black)
        XCTAssertEqual(paint.cells[2].background, .white)
        XCTAssertNil(paint.cursor)
    }

    /// A mid-line insert shifts the rest of the line right: each shifted character
    /// keeps the colours of the cell it came from, and replaces what is on screen.
    func testShiftedCharactersKeepTheirOwnAttributes() {
        // "a" plain, "B" bold red (1;31), "c" inverse; the user inserts "x" before "B".
        let screen = [[cell("a"), cell("B", sgr: "1;31"), cell("c", sgr: "7"), cell("")]]
        let p = EchoPrediction(cells: [.init(row: 0, col: 1, text: "x", flagged: false),
                                       .init(row: 0, col: 2, text: "B", flagged: false,
                                             styleFrom: .init(row: 0, col: 1)),
                                       .init(row: 0, col: 3, text: "c", flagged: false,
                                             styleFrom: .init(row: 0, col: 2))],
                               cursor: .init(row: 0, col: 2), afterOutput: 0, afterResizes: 0)
        let paint = PredictionPaint.make(p, screen: screen, metrics: metrics, style: style(),
                                         caretColor: .green, caretTextColor: .black, focused: true)
        XCTAssertEqual(paint.cells.map(\.text), ["x", "B", "c"])
        XCTAssertEqual(paint.cells[0].foreground, .white, "typed: from its left neighbour, plain")
        XCTAssertFalse(paint.cells[0].font.fontDescriptor.symbolicTraits.contains(.traitBold))
        XCTAssertEqual(paint.cells[1].foreground, style().palette[9], "shifted B keeps bold red, not c's inverse")
        XCTAssertTrue(paint.cells[1].font.fontDescriptor.symbolicTraits.contains(.traitBold))
        XCTAssertEqual(paint.cells[1].background, .black)
        XCTAssertEqual(paint.cells[2].foreground, .black, "shifted c keeps its inverse, not B's red")
        XCTAssertEqual(paint.cells[2].background, .white)
        XCTAssertEqual(paint.cells[1].rect, CGRect(x: 16, y: 0, width: 8, height: 16), "over the visible c")
        XCTAssertEqual(paint.cursor?.text, "B", "the predicted character under the cursor")
    }

    /// A deletion pulls the line left; the vacated last cell is predicted blank (" "),
    /// painted with its background over the character still on screen.
    func testBlankCellReplacesAVisibleCharacter() {
        let screen = [[cell("a"), cell("b", sgr: "44"), cell("c", sgr: "44")]]
        let p = EchoPrediction(cells: [.init(row: 0, col: 1, text: "c", flagged: false, styleFrom: .init(row: 0, col: 2)),
                                       .init(row: 0, col: 2, text: " ", flagged: false)],
                               cursor: nil, afterOutput: 0, afterResizes: 0)
        var blueStyle = style()
        let blue = UIColor(red: 0, green: 0, blue: 1, alpha: 1)
        blueStyle.palette[4] = blue
        let paint = PredictionPaint.make(p, screen: screen, metrics: metrics, style: blueStyle,
                                         caretColor: .green, caretTextColor: .black, focused: true)
        XCTAssertEqual(paint.cells.count, 2)
        XCTAssertEqual(paint.cells[1].text, " ")
        XCTAssertEqual(paint.cells[1].background, blue, "blank, in the background of the cell to its left")
        // Drawn: the blank cell is filled with its background and no glyph, so the "c"
        // underneath is covered.
        let view = PredictionOverlayView(frame: CGRect(x: 0, y: 0, width: 24, height: 16))
        view.paint = paint
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let image = renderer.image { _ in view.draw(view.bounds) }
        let pixel = Self.pixel(image, x: 20, y: 8)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        blue.getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertEqual(pixel.r, r, accuracy: 0.02)
        XCTAssertEqual(pixel.g, g, accuracy: 0.02)
        XCTAssertEqual(pixel.b, b, accuracy: 0.02)
        XCTAssertEqual(pixel.a, 1, accuracy: 0.02, "opaque: whatever SwiftTerm drew there is hidden")
    }

    private static func pixel(_ image: UIImage, x: Int, y: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return (0, 0, 0, 0)
        }
        let offset = y * cg.bytesPerRow + x * (cg.bitsPerPixel / 8)
        let info = cg.bitmapInfo
        let alphaFirst = [CGImageAlphaInfo.premultipliedFirst, .first, .noneSkipFirst].contains(cg.alphaInfo)
        let little = info.contains(.byteOrder32Little)
        var c = (0..<4).map { CGFloat(bytes[offset + $0]) / 255 }
        if little { c.reverse() }
        if alphaFirst { c = [c[1], c[2], c[3], c[0]] }
        return (c[0], c[1], c[2], c[3])
    }

    func testCursorBlockShowsWhatIsUnderIt() {
        let screen = [[cell("a"), cell("b"), cell("日", width: 2), cell(""), cell("")]]
        func cursorText(at col: Int, predicted: [EchoPrediction.Cell] = []) -> String? {
            let p = EchoPrediction(cells: predicted, cursor: .init(row: 0, col: col), afterOutput: 0, afterResizes: 0)
            return PredictionPaint.make(p, screen: screen, metrics: metrics, style: style(),
                                        caretColor: .green, caretTextColor: .black, focused: true).cursor?.text
        }
        XCTAssertEqual(cursorText(at: 1), "b", "a real character")
        XCTAssertEqual(cursorText(at: 2), " ", "a wide one does not fit in the block")
        XCTAssertEqual(cursorText(at: 4), " ")
        XCTAssertEqual(cursorText(at: 4, predicted: [.init(row: 0, col: 4, text: "z", flagged: false)]), "z",
                       "a predicted character wins")
        let p = EchoPrediction(cells: [], cursor: .init(row: 0, col: 3), afterOutput: 0, afterResizes: 0)
        let cursor = PredictionPaint.make(p, screen: screen, metrics: metrics, style: style(),
                                          caretColor: .green, caretTextColor: .black, focused: false).cursor
        XCTAssertEqual(cursor?.rect, CGRect(x: 24, y: 0, width: 8, height: 16))
        XCTAssertEqual(cursor?.filled, false, "hollow without the keyboard")
    }

    func testColours() {
        let s = style()
        XCTAssertEqual(s.color(.trueColor(red: 255, green: 0, blue: 0), isForeground: true, isBold: false),
                       UIColor(red: 1, green: 0, blue: 0, alpha: 1))
        XCTAssertEqual(s.color(.ansi256(code: 200), isForeground: true, isBold: true), s.palette[200])
        XCTAssertEqual(s.color(.defaultInvertedColor, isForeground: true, isBold: false), .black)
        let dim = s.resolve(attribute(sgr: "2"))
        var white: CGFloat = 0, alpha: CGFloat = 0
        dim.foreground.getWhite(&white, alpha: &alpha)
        XCTAssertEqual(white, 0.5, accuracy: 0.01, "dim: halfway to the background")
    }
}

final class PredictionSettingsTests: XCTestCase {
    func testModePersistsAndDefaultsToAdaptive() throws {
        let suite = "clack-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppSettings.predictionMode(in: defaults), .adaptive)
        AppSettings.setPredictionMode(.never, in: defaults)
        XCTAssertEqual(AppSettings.predictionMode(in: defaults), .never)
        XCTAssertEqual(AppSettings.predictionMode(in: try XCTUnwrap(UserDefaults(suiteName: suite))), .never,
                       "read back through a fresh instance")
        defaults.set("bogus", forKey: AppSettings.predictionModeKey)
        XCTAssertEqual(AppSettings.predictionMode(in: defaults), .adaptive)
    }

    func testLocale() {
        XCTAssertEqual(SessionLocale.lang(languageCode: "de", regionCode: "AT"), "de_AT.UTF-8")
        XCTAssertEqual(SessionLocale.lang(languageCode: "EN", regionCode: "gb"), "en_GB.UTF-8")
        XCTAssertEqual(SessionLocale.lang(languageCode: "fil", regionCode: "PH"), "fil_PH.UTF-8")
        XCTAssertEqual(SessionLocale.lang(languageCode: "en", regionCode: nil), "en_US.UTF-8")
        XCTAssertEqual(SessionLocale.lang(languageCode: "en", regionCode: "001"), "en_US.UTF-8", "a non-country region")
        XCTAssertEqual(SessionLocale.lang(languageCode: nil, regionCode: "US"), "en_US.UTF-8")
        XCTAssertEqual(SessionLocale.lang(locale: Locale(identifier: "fr_CA")), "fr_CA.UTF-8")
        XCTAssertEqual(SessionLocale.sshOptions(locale: Locale(identifier: "ja_JP")).environment, ["LANG": "ja_JP.UTF-8"])
    }
}

/// A transport offering predictions and roaming, driven by the test.
final class FakePredictiveTransport: PredictiveTransport, RoamingTransport, @unchecked Sendable {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let predictionStream: AsyncStream<EchoPrediction>
    private let predictionContinuation: AsyncStream<EchoPrediction>.Continuation
    private let lock = NSLock()
    private var _roams = 0
    private var _modes: [PredictionMode] = []
    private var _resizes = 0
    var roams: Int { lock.withLock { _roams } }
    var modes: [PredictionMode] { lock.withLock { _modes } }
    var resizes: Int { lock.withLock { _resizes } }

    init() {
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        (predictionStream, predictionContinuation) = AsyncStream.makeStream(of: EchoPrediction.self)
    }

    func push(_ event: TransportEvent) {
        continuation.yield(event)
        if case .closed = event { continuation.finish(); predictionContinuation.finish() }
    }
    func predict(_ p: EchoPrediction) { predictionContinuation.yield(p) }

    func predictionUpdates() -> AsyncStream<EchoPrediction> { predictionStream }
    func setPredictionMode(_ mode: PredictionMode) async { lock.withLock { _modes.append(mode) } }
    func roam() async { lock.withLock { _roams += 1 } }
    func send(_ bytes: Data) async throws {}
    func resize(_ size: TerminalSize) async throws { lock.withLock { _resizes += 1 } }
    func close() async { push(.closed(nil)) }
}

@MainActor
final class SessionPredictionTests: XCTestCase {
    private final class Sink: TerminalOutputSink {
        var fed = 0
        var changes = 0
        func feed(_ data: Data) { fed += 1 }
        func predictionsChanged() { changes += 1 }
    }

    func testForegroundRoamsALiveSessionOnly() async throws {
        let center = NotificationCenter()
        let transport = FakePredictiveTransport()
        let session = TerminalSession(title: "t", notifications: center) { _ in transport }
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil { session.state == .running }
        XCTAssertEqual(transport.roams, 0, "not running yet when that was posted")

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await waitUntil { transport.roams == 1 }
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        transport.push(.closed(nil))
        try await waitUntil { session.state == .ended(failure: nil) }
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.roams, 1, "only the injected center, only while running")
    }

    func testPredictionsFollowOutputsDrawnResizesAndMode() async throws {
        let transport = FakePredictiveTransport()
        let session = TerminalSession(title: "t", predictionMode: .always) { _ in transport }
        let sink = Sink()
        session.attach(sink)
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil { session.state == .running && session.offersPredictions }
        try await waitUntil { transport.modes == [.always] && transport.resizes == 1 }

        func shown() -> String? {
            session.visiblePrediction(scrolledBack: false, cols: 30, rows: 12).map { $0.cells.map(\.text).joined() }
        }
        // The session sent one resize when it started.
        transport.predict(prediction("ab", after: 0, resizes: 1))
        try await waitUntil { shown() == "ab" }
        transport.push(.output(Data("a".utf8)))
        transport.predict(prediction("b", after: 1, resizes: 1))
        try await waitUntil { sink.fed == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(shown(), "ab", "the output is fed but not drawn")
        XCTAssertFalse(session.predictionSettled)
        session.predictionFrameRendered()
        XCTAssertEqual(shown(), "b")

        session.terminalResized(TerminalSize(cols: 40, rows: 12))
        XCTAssertNil(session.visiblePrediction(scrolledBack: false, cols: 40, rows: 12), "resized: hidden at once")

        session.setPredictionMode(.never)
        XCTAssertEqual(session.predictionMode, .never)
        try await waitUntil { transport.modes == [.always, .never] }

        transport.push(.closed(nil))
        try await waitUntil { session.state == .ended(failure: nil) }
        XCTAssertFalse(session.offersPredictions)
    }

    func testDemoEchoModePredictsThenEchoes() async throws {
        let demo = DemoTransport(size: TerminalSize(cols: 40, rows: 10), echo: .init(delay: 0.2))
        let updates = demo.predictionUpdates()
        var outputs = 0
        let pump = Task { for await event in demo.events { if case .output = event { outputs += 1 } }; return outputs }
        try await demo.send(Data("hi".utf8))
        var iterator = updates.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first?.cells.map(\.text).joined(), "hi")
        XCTAssertEqual(first?.cursor?.col, (first?.cells.last?.col ?? 0) + 1)
        let after = await iterator.next()
        XCTAssertEqual(after?.cells, [], "echoed: nothing left to predict")
        XCTAssertEqual(after?.afterOutput, (first?.afterOutput ?? 0) + 1, "valid after the echo")
        await demo.close()
        _ = await pump.value
    }

    func testStallRightAfterResumeIsHeldBackBriefly() async throws {
        let center = NotificationCenter()
        let transport = FakePredictiveTransport()
        let session = TerminalSession(title: "t", notifications: center, stallGraceAfterResume: 0.3) { _ in transport }
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil { session.state == .running }

        // Not resumed: shown at once, as before.
        let since = Date(timeIntervalSince1970: 1_000)
        transport.push(.connectivity(.stalled(since: since)))
        try await waitUntil { session.stalledSince == since }
        transport.push(.connectivity(.live))
        try await waitUntil { session.stalledSince == nil }

        // Resumed, stalled, live again within the grace: never shown.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        transport.push(.connectivity(.stalled(since: since)))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(session.stalledSince)
        transport.push(.connectivity(.live))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(session.stalledSince, "the round trip after the roam cleared it")

        // Resumed and still stalled after the grace: shown.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        transport.push(.connectivity(.stalled(since: since)))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(session.stalledSince)
        try await waitUntil { session.stalledSince == since }
        transport.push(.closed(nil))
        try await waitUntil { session.state == .ended(failure: nil) }
        XCTAssertNil(session.stalledSince)
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for condition"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
