import SwiftTerm
import UIKit

/// Keeps a `PredictionOverlayView` over one terminal view in step with SwiftTerm's own
/// frames (see PredictionOverlayView.swift for the facts this relies on).
///
/// - `frameDrawn()` is called from the view delegate's `rangeChanged`, inside
///   SwiftTerm's frame tick: everything fed so far is in the frame being drawn, so the
///   session counts it as drawn, and the screen contents are copied now (later feeds in
///   the same run-loop pass belong to the next frame).
/// - `invalidate()`: a prediction arrived, a resize went out, the mode changed.
/// - Just before Core Animation's commit, `commit()` lays the overlay out and paints it,
///   or hides it. Outside a frame it only draws when nothing fed is still undrawn;
///   otherwise it waits for the frame that is coming.
///
/// Never drawn when anything does not line up: SwiftTerm's grid recomputed from the
/// font must give the terminal's size, and the caret, when shown, must sit where the
/// copied cursor position says. A mismatch hides the overlay (and is logged once).
@MainActor
final class PredictionPresenter {
    private weak var terminalView: SessionTerminalView?
    private weak var session: TerminalSession?
    let overlay = PredictionOverlayView(frame: .zero)
    private var observer: CFRunLoopObserver?
    private var needsCommit = false
    private var frameScreen: TerminalContentSnapshot?
    private weak var hiddenCaret: UIView?
    private var loggedMismatch = false
    private var paletteSource: [SwiftTerm.Color] = []
    private var palette: [UIColor] = []
    private var fontsSource: UIFont?
    private var fonts: TerminalCellStyle.Fonts?

    init(terminalView: SessionTerminalView, session: TerminalSession) {
        self.terminalView = terminalView
        self.session = session
        overlay.isHidden = true
        terminalView.addSubview(overlay)
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
            true, Self.beforeCoreAnimationCommit
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.commitIfNeeded() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    /// Core Animation commits at order 2,000,000 on the same activities.
    static let beforeCoreAnimationCommit: CFIndex = 1_999_999

    func detach() {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
            self.observer = nil
        }
        hide()
        overlay.removeFromSuperview()
    }

    func frameDrawn() {
        guard let session, let terminalView else { return }
        session.predictionFrameRendered()
        guard session.mayShowPrediction else {
            // Nothing to draw: skip copying the screen on every frame of output.
            frameScreen = nil
            if !overlay.isHidden { needsCommit = true }
            return
        }
        frameScreen = terminalView.terminalContentSnapshot(region: .viewport)
        needsCommit = true
    }

    func invalidate() {
        needsCommit = true
    }

    private func commitIfNeeded() {
        guard needsCommit else { return }
        needsCommit = false
        commit()
    }

    private func commit() {
        guard let session, let terminalView else { return hide() }
        guard session.mayShowPrediction else {
            frameScreen = nil
            return hide()
        }
        var screen = frameScreen
        frameScreen = nil
        if screen == nil {
            guard session.predictionSettled else {
                // Undrawn output: the frame that draws it decides. Until then, what is
                // on screen stays consistent with the overlay already shown, unless
                // there is nothing to show at all any more.
                if overlay.isHidden == false, lastGrid.map({ session.visiblePrediction(
                    scrolledBack: false, cols: $0.cols, rows: $0.rows) }) == nil {
                    hide()
                }
                return
            }
            screen = terminalView.terminalContentSnapshot(region: .viewport)
        }
        guard let screen else { return hide() }
        let cols = screen.dimensions.cols, rows = screen.dimensions.rows
        lastGrid = (cols, rows)
        let scrolledBack = screen.capturedRange.lowerBound != screen.liveTopRow
        guard let prediction = session.visiblePrediction(scrolledBack: scrolledBack, cols: cols, rows: rows),
              screen.rows.count == rows
        else { return hide() }

        let scale = terminalView.window?.screen.scale ?? UIScreen.main.scale
        let metrics = TerminalCellMetrics.measure(font: terminalView.font, lineSpacing: terminalView.lineSpacing,
                                                  scale: scale)
        let grid = metrics.grid(fitting: terminalView.bounds.size)
        guard grid.cols == cols, grid.rows == rows else {
            return mismatch("grid \(grid) from the font, terminal \(cols)x\(rows)")
        }
        let liveTop = terminalView.contentSize.height - CGFloat(rows) * metrics.cellHeight
        let caret = caretView(in: terminalView)
        if let caret {
            let cursorRow = screen.cursorRow - screen.liveTopRow
            let expectedY = liveTop + CGFloat(cursorRow) * metrics.cellHeight
            guard abs(caret.frame.height - metrics.cellHeight) < 0.01,
                  abs(caret.frame.minY - expectedY) < 0.5 else {
                return mismatch("caret at \(caret.frame), expected row \(cursorRow) at y \(expectedY)")
            }
        }

        let style = TerminalCellStyle(fonts: fonts(for: terminalView.font), palette: palette(for: screen.palette),
                                      defaultForeground: terminalView.nativeForegroundColor,
                                      defaultBackground: terminalView.nativeBackgroundColor,
                                      useBrightColors: terminalView.useBrightColors,
                                      collapseBrightColorsToBase: terminalView.collapseBrightColorsToBase)
        var paint = PredictionPaint.make(prediction, screen: screen.rows.map(\.cells), metrics: metrics, style: style,
                                         caretColor: terminalView.caretColor,
                                         caretTextColor: terminalView.caretTextColor ?? terminalView.nativeBackgroundColor,
                                         focused: terminalView.isFirstResponder)
        // Only one caret: ours replaces SwiftTerm's while shown. When SwiftTerm shows
        // none (the remote program hid the cursor), neither do we.
        if paint.cursor != nil {
            if let caret {
                caret.isHidden = true
                hiddenCaret = caret
            } else {
                paint.cursor = nil
            }
        } else {
            restoreCaret()
        }
        overlay.frame = CGRect(origin: CGPoint(x: 0, y: liveTop), size: metrics.screenSize(cols: cols, rows: rows))
        overlay.paint = paint
        if overlay.isHidden { session.predictionOverlay(visible: true) }
        overlay.isHidden = false
        terminalView.bringSubviewToFront(overlay)
    }

    private var lastGrid: (cols: Int, rows: Int)?

    private func hide() {
        restoreCaret()
        if !overlay.isHidden {
            overlay.isHidden = true
            overlay.paint = PredictionPaint()
            session?.predictionOverlay(visible: false)
        }
    }

    private func restoreCaret() {
        hiddenCaret?.isHidden = false
        hiddenCaret = nil
    }

    private func mismatch(_ what: String) {
        if !loggedMismatch {
            loggedMismatch = true
            NSLog("Clack: prediction overlay not drawn, geometry does not line up: %@", what)
        }
        hide()
    }

    /// SwiftTerm's caret is a subview of its own class, in the view only while shown.
    private func caretView(in view: UIView) -> UIView? {
        view.subviews.first { $0 !== overlay && String(describing: type(of: $0)) == "CaretView" }
    }

    private func palette(for colors: [SwiftTerm.Color]) -> [UIColor] {
        if colors != paletteSource {
            paletteSource = colors
            palette = colors.map(TerminalCellStyle.uiColor)
        }
        return palette
    }

    private func fonts(for font: UIFont) -> TerminalCellStyle.Fonts {
        if let fonts, fontsSource == font { return fonts }
        let made = TerminalCellStyle.Fonts(base: font)
        fontsSource = font
        fonts = made
        return made
    }
}
