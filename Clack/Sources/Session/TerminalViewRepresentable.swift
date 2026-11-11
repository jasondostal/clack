import ClackTransport
import SwiftTerm
import SwiftUI
import UIKit

/// SwiftTerm's `TerminalView` for SwiftUI. Bytes it wants to send and its size
/// changes go to the session; the session feeds it transport output.
struct TerminalViewRepresentable: UIViewRepresentable {
    let session: TerminalSession
    let controls: TerminalControls
    let wantsKeyboard: Bool
    /// The key row's hide-keyboard key (false: the session bar has the keyboard key).
    var hideKeyInRow = true

    func makeCoordinator() -> Coordinator { Coordinator(session: session, controls: controls) }

    func makeUIView(context: Context) -> SessionTerminalView {
        // Start at a 1x1 grid so the first real layout always reports a size change.
        var options = TerminalOptions.default
        options.cols = 1
        options.rows = 1
        options.scrollback = 10_000
        options.termName = "xterm-256color"
        // Colours 16-255 stay the standard xterm cube and grey ramp (programs pick
        // those by number); only the 16 ANSI colours follow the theme.
        options.ansi256PaletteStrategy = .xterm
        let view = SessionTerminalView(frame: .zero,
                                       font: Typeface.terminal(size: TerminalFontSize.initial()),
                                       options: options)
        Self.apply(Palette.current, to: view)
        view.keyboardAppearance = .dark
        view.optionAsMetaKey = true
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no

        let accessory = KeyAccessoryView(terminal: view, includesHideKey: hideKeyInRow)
        view.inputAccessoryView = accessory
        view.onMultilinePaste = { [weak controls] text in controls?.paste(text) }
        view.onControlLatchChange = { [weak accessory] state in accessory?.setControlState(state) }
        #if DEBUG
        // Screenshot states for the ctrl key: -debugCtrl oneShot|locked.
        switch LaunchOptions.debugCtrl {
        case "oneShot": view.controlLatch.tap(at: 0)
        case "locked": view.controlLatch.tap(at: 0); view.controlLatch.tap(at: 0.1)
        default: break
        }
        #endif

        // `rangeChanged` on every drawn frame: when predictions may be redrawn.
        view.notifyUpdateChanges = true
        view.terminalDelegate = context.coordinator
        context.coordinator.view = view
        controls.view = view
        context.coordinator.predictions = PredictionPresenter(terminalView: view, session: session)
        session.attach(context.coordinator)
        context.coordinator.addGestures(to: view)

        context.coordinator.applyKeyboard(wantsKeyboard)
        #if DEBUG
        context.coordinator.applyDebugState()
        #endif
        return view
    }

    /// The theme's terminal colours: 16 ANSI colours, foreground, background, cursor,
    /// selection; links always underlined (OSC 8), selection handles in the accent.
    static func apply(_ palette: Palette, to view: SessionTerminalView) {
        let scheme = palette.terminal
        view.installColors(scheme.ansi.map(\.terminalColor))
        view.nativeBackgroundColor = scheme.background.uiColor
        view.nativeForegroundColor = scheme.foreground.uiColor
        view.caretColor = scheme.cursor.uiColor
        view.caretTextColor = scheme.cursorText.uiColor
        view.selectedTextBackgroundColor = scheme.selection.uiColor
        view.selectionHandleColor = palette.accent.uiColor
        view.linkHighlightMode = .always
        // Not `view.backgroundColor`: on this scroll view it clears the layer colour
        // SwiftTerm paints the default background with.
    }

    func updateUIView(_ uiView: SessionTerminalView, context: Context) {
        context.coordinator.applyKeyboard(wantsKeyboard)
    }

    static func dismantleUIView(_ uiView: SessionTerminalView, coordinator: Coordinator) {
        coordinator.predictions?.detach()
        coordinator.predictions = nil
        uiView.terminalDelegate = nil
        closeWhenRendererIdle(uiView)
    }

    /// SwiftTerm requires `updateUiClosed()` on permanent teardown; it returns false
    /// while the GPU still holds work, in which case it must be retried.
    private static func closeWhenRendererIdle(_ view: SessionTerminalView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { closeWhenRendererIdle(view) }
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate, TerminalOutputSink, UIGestureRecognizerDelegate {
        let session: TerminalSession
        let controls: TerminalControls
        weak var view: SessionTerminalView?
        var predictions: PredictionPresenter?

        private var keyboardWanted: Bool?
        /// What the program set as the window title (OSC 0/2), for bell notifications.
        private var terminalTitle: String?
        private var pinchStartSize: CGFloat = TerminalFontSize.standard

        init(session: TerminalSession, controls: TerminalControls) {
            self.session = session
            self.controls = controls
        }

        // MARK: Gestures

        func addGestures(to view: SessionTerminalView) {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            view.addGestureRecognizer(pinch)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
        }

        /// Pinch: whole points between the limits, a light tick per point, the size and
        /// grid shown while pinching. Setting the font makes SwiftTerm re-fit its grid,
        /// which reports the new size through `sizeChanged` (and on to the transport).
        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            guard let view else { return }
            switch gesture.state {
            case .began:
                pinchStartSize = view.font.pointSize
                setFontSize(view.font.pointSize, final: false)
            case .changed:
                setFontSize(TerminalFontSize.pinched(from: pinchStartSize, scale: gesture.scale), final: false)
            case .ended, .cancelled, .failed:
                setFontSize(view.font.pointSize, final: true)
                TerminalFontSize.save(view.font.pointSize)
            default:
                break
            }
        }

        func setFontSize(_ size: CGFloat, final: Bool, readoutStays: Bool = false) {
            guard let view else { return }
            let size = TerminalFontSize.clamp(size)
            if abs(view.font.pointSize - size) > 0.01 {
                view.font = Typeface.terminal(size: size)
                Haptics.key()
                predictions?.invalidate()
            }
            let scale = view.window?.screen.scale ?? UIScreen.main.scale
            let metrics = TerminalCellMetrics.measure(font: view.font, lineSpacing: view.lineSpacing, scale: scale)
            let grid = metrics.grid(fitting: view.bounds.size)
            controls.showReadout(FontReadout(size: size, cols: grid.cols, rows: grid.rows),
                                 hideAfter: readoutStays ? nil : (final ? 0.9 : nil))
            if final {
                UIAccessibility.post(notification: .announcement, argument: "Text size \(Int(size)) points, \(grid.cols) by \(grid.rows)")
            }
        }

        /// A tap on a URL printed in the output (not an OSC 8 link: SwiftTerm reports
        /// those itself, through `requestOpenLink`). Ignored while the program takes
        /// mouse clicks, and decided a beat later so SwiftTerm's own link wins.
        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view else { return }
            guard let snapshot = view.terminalContentSnapshot(region: .viewport) else { return }
            guard snapshot.inputState.mouseMode == .off || !view.allowMouseReporting else { return }
            let scale = view.window?.screen.scale ?? UIScreen.main.scale
            let metrics = TerminalCellMetrics.measure(font: view.font, lineSpacing: view.lineSpacing, scale: scale)
            let point = gesture.location(in: view)
            let row = Int((point.y - view.contentOffset.y) / metrics.cellHeight)
            let col = Int(point.x / metrics.cellWidth)
            guard row >= 0, row < snapshot.rows.count else { return }
            let cells = snapshot.rows[row].cells.map { $0.width == 0 ? "" : ($0.text.isEmpty ? " " : $0.text) }
            guard let url = LinkDetector.url(inCells: cells, at: col) else { return }
            DispatchQueue.main.async { [weak self] in self?.controls.requestOpen(url) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        #if DEBUG
        /// -debugPinchTo <points>, -debugPinchReadout, -debugPaste, -debugLink.
        func applyDebugState() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let view = self.view else { return }
                if let size = LaunchOptions.pinchTo {
                    self.setFontSize(size, final: true, readoutStays: LaunchOptions.pinchReadout)
                } else if LaunchOptions.pinchReadout {
                    self.setFontSize(view.font.pointSize, final: false, readoutStays: true)
                }
                if let text = LaunchOptions.paste { self.controls.paste(text) }
                if let link = LaunchOptions.link, let url = LinkDetector.openableURL(link) { self.controls.requestOpen(url) }
            }
            if LaunchOptions.selectAll {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    self?.view?.selectAll(nil)
                }
            }
            if LaunchOptions.hideKeyboard {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    _ = self?.view?.resignFirstResponder()
                }
            }
        }
        #endif

        /// Raises or drops the keyboard when the wanted state changes (not on every
        /// update, so a user who hid the keyboard isn't fought).
        func applyKeyboard(_ wanted: Bool) {
            guard wanted != keyboardWanted else { return }
            keyboardWanted = wanted
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view else { return }
                if wanted { _ = view.becomeFirstResponder() } else { _ = view.resignFirstResponder() }
            }
        }

        // TerminalOutputSink
        func feed(_ data: Data) {
            guard let view else { return }
            data.withUnsafeBytes { raw in
                view.feed(byteArray: ArraySlice(raw.bindMemory(to: UInt8.self)))
            }
        }

        func predictionsChanged() {
            predictions?.invalidate()
        }

        func screenPreview() -> ScreenPreview? {
            view?.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)).map(ScreenPreview.init)
        }

        // TerminalViewDelegate
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.userInput(Data(data))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            let bounds = source.bounds.size
            let scale = source.window?.screen.scale ?? UIScreen.main.scale
            session.terminalResized(TerminalSize(
                cols: newCols, rows: newRows,
                pixelWidth: Int(bounds.width * scale), pixelHeight: Int(bounds.height * scale)))
        }

        func setTerminalTitle(source: TerminalView, title: String) { terminalTitle = title }
        /// The terminal bell: feedback on screen, a notification out of sight (SessionBell).
        func bell(source: TerminalView) { SessionBell.shared.ring(from: session, terminalTitle: terminalTitle, view: view) }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            controls.workingDirectory = directory
        }
        func scrolled(source: TerminalView, position: Double) {
            predictions?.invalidate()
        }

        /// Called inside SwiftTerm's frame tick for every frame it draws.
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            predictions?.frameDrawn()
        }

        /// An OSC 8 hyperlink was tapped: ask before opening it.
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            guard let url = LinkDetector.openableURL(request.link) else { return }
            controls.requestOpen(url)
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = text
            }
        }
    }
}
