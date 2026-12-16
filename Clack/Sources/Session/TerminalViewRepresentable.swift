import ClackTransport
import SwiftTerm
import SwiftUI
import UIKit

/// One session's terminal view, kept for the session's whole life rather than its
/// screen's: the emulator state (screen, scrollback, modes), the key row, the
/// prediction overlay and the OSC 7 folder all live here, so leaving the session
/// screen and coming back finds everything as it was. Off screen (no window) SwiftTerm
/// stops its frame driver, so a hidden session keeps parsing output into its buffer
/// without drawing it. `close()` is the permanent teardown, when the session ends.
@MainActor
final class TerminalHost {
    let session: TerminalSession
    let controls: TerminalControls
    let coordinator: TerminalViewRepresentable.Coordinator
    /// Find in this session's scrollback (the bar's state and its matches).
    let find: FindController
    /// Programs on the server copying to the clipboard (OSC 52).
    let remoteCopy: RemoteCopyController
    private let snapshotSource = TerminalSnapshotSource()
    private var terminalView: SessionTerminalView?
    /// What the view's colours and key row were built with (a theme picked in Settings
    /// while the session was off screen is applied when it comes back).
    private var builtPalette: Palette?
    private var builtHideKeyInRow: Bool?
    private(set) var isClosed = false

    /// The size a terminal last had on screen: a session opened (or restored) out of
    /// sight is laid out at it, so it has a grid to connect or resume with.
    static var lastOnScreenSize: CGSize?

    init(session: TerminalSession, controls: TerminalControls? = nil) {
        let controls = controls ?? TerminalControls()
        self.session = session
        self.controls = controls
        coordinator = TerminalViewRepresentable.Coordinator(session: session, controls: controls)
        find = FindController(worker: FindWorker(source: snapshotSource))
        remoteCopy = RemoteCopyController(title: { [weak session] in session?.title ?? "The server" })
        controls.find = find
        find.keyboard = controls
        coordinator.find = find
        coordinator.remoteCopy = remoteCopy
    }

    /// The view, built on first use. Re-applies the theme if it changed meanwhile.
    func view(hideKeyInRow: Bool) -> SessionTerminalView {
        if let terminalView {
            refresh(terminalView, hideKeyInRow: hideKeyInRow)
            return terminalView
        }
        let view = Self.makeTerminalView()
        terminalView = view
        builtPalette = Palette.current
        TerminalViewRepresentable.apply(Palette.current, to: view)
        installKeyRow(on: view, hideKeyInRow: hideKeyInRow)
        view.onMultilinePaste = { [weak controls] text in controls?.paste(text) }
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
        view.terminalDelegate = coordinator
        coordinator.view = view
        controls.view = view
        coordinator.predictions = PredictionPresenter(terminalView: view, session: session)
        let highlights = FindHighlightPresenter(view: view)
        coordinator.findHighlights = highlights
        find.viewport = highlights
        snapshotSource.view = view
        coordinator.observeClipboard(of: view)
        session.attach(coordinator)
        coordinator.addGestures(to: view)
        #if DEBUG
        coordinator.applyDebugState()
        #endif
        return view
    }

    /// The view if it has been built.
    var builtView: SessionTerminalView? { terminalView }

    private static func makeTerminalView() -> SessionTerminalView {
        // Start at a 1x1 grid so the first real layout always reports a size change.
        var options = TerminalOptions.default
        options.cols = 1
        options.rows = 1
        options.scrollback = 10_000
        #if DEBUG
        // XCTest waits for the repeating cursor animation before every tap.
        if UserDefaults.standard.bool(forKey: "debugSteadyCursor") { options.cursorStyle = .steadyBlock }
        #endif
        options.termName = "xterm-256color"
        // Colours 16-255 stay the standard xterm cube and grey ramp (programs pick
        // those by number); only the 16 ANSI colours follow the theme.
        options.ansi256PaletteStrategy = .xterm
        let view = SessionTerminalView(frame: .zero,
                                       font: Typeface.terminal(size: TerminalFontSize.initial()),
                                       options: options)
        view.keyboardAppearance = .dark
        view.optionAsMetaKey = true
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        return view
    }

    private func installKeyRow(on view: SessionTerminalView, hideKeyInRow: Bool) {
        let accessory = KeyAccessoryView(terminal: view, includesHideKey: hideKeyInRow)
        view.inputAccessoryView = accessory
        view.onControlLatchChange = { [weak accessory] state in accessory?.setControlState(state) }
        accessory.setControlState(view.controlLatch.state)
        builtHideKeyInRow = hideKeyInRow
    }

    /// The key row and the terminal read the palette when built: rebuild what changed.
    private func refresh(_ view: SessionTerminalView, hideKeyInRow: Bool) {
        let palette = Palette.current
        guard palette != builtPalette || hideKeyInRow != builtHideKeyInRow else { return }
        if palette != builtPalette {
            TerminalViewRepresentable.apply(palette, to: view)
            builtPalette = palette
        }
        installKeyRow(on: view, hideKeyInRow: hideKeyInRow)
        if view.isFirstResponder { view.reloadInputViews() }
    }

    /// Gives a terminal that is not on screen a grid (`size`, or the last on-screen
    /// one), so a session opened or restored out of sight can connect or resume.
    func layoutOffscreen(size: CGSize? = nil) {
        let view = view(hideKeyInRow: KeyRowVariant.current == .hideKeyInRow)
        guard view.superview == nil else { return }
        let size = size ?? Self.lastOnScreenSize ?? Self.fallbackSize
        view.frame = CGRect(origin: .zero, size: size)
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    /// The session is about to go off screen (while its view is still in the window):
    /// note whether the keyboard is up, so it comes back up with the session.
    func leavingScreen() {
        guard let terminalView, terminalView.window != nil else { return }
        // The find bar closes; the keyboard it borrowed counts as the terminal's.
        let findHadKeyboard = find.close(restoreKeyboard: false)
        coordinator.leavingScreen(keyboardUp: terminalView.isFirstResponder || controls.keyboardLent || findHadKeyboard)
        controls.keyboardLent = false
    }

    private static var fallbackSize: CGSize {
        let screen = UIScreen.main.bounds.size
        // Portrait with the keyboard up, roughly; it re-fits once on screen.
        return CGSize(width: max(320, screen.width - 6), height: max(240, screen.height * 0.45))
    }

    /// The last rows of the screen up to the cursor, as plain text (the hosts screen's
    /// preview of an open session). Empty when nothing has been drawn yet.
    func previewLines(_ count: Int) -> [String] {
        guard let snapshot = terminalView?.terminalContentSnapshot(region: .viewport) else { return [] }
        let lines = snapshot.rows.map { row -> String in
            // Cells never written to hold NUL, not a space: `isBlank` covers both.
            var text = row.cells.map { $0.width == 0 ? "" : ($0.isBlank ? " " : $0.text) }.joined()
            while text.last == " " { text.removeLast() }
            return text
        }
        return Self.tail(lines, cursorRow: snapshot.cursorRow - snapshot.liveTopRow, count: count)
    }

    /// Up to `count` lines ending at the cursor's row (or the last line with text, if
    /// that is lower), without blank lines leading.
    static func tail(_ lines: [String], cursorRow: Int, count: Int) -> [String] {
        guard count > 0, !lines.isEmpty else { return [] }
        let lastText = lines.lastIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? -1
        let end = min(lines.count - 1, max(cursorRow, lastText))
        guard end >= 0 else { return [] }
        var shown = Array(lines[max(0, end - count + 1)...end])
        while shown.count > 1, let first = shown.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            shown.removeFirst()
        }
        return shown
    }

    /// Permanent teardown (the session is over and closed).
    func close() {
        guard !isClosed else { return }
        isClosed = true
        find.close(restoreKeyboard: false)
        coordinator.findHighlights?.close()
        coordinator.findHighlights = nil
        coordinator.clipboardObservation = nil
        coordinator.predictions?.detach()
        coordinator.predictions = nil
        guard let view = terminalView else { return }
        view.terminalDelegate = nil
        if view.isFirstResponder { _ = view.resignFirstResponder() }
        view.removeFromSuperview()
        TerminalViewRepresentable.closeWhenRendererIdle(view)
    }
}

/// Holds a session's persistent terminal view while it is on screen (SwiftUI makes and
/// drops these; the terminal view itself stays with its `TerminalHost`).
final class TerminalContainerView: UIView {
    private(set) weak var terminal: SessionTerminalView?

    func embed(_ view: SessionTerminalView) {
        if view.superview !== self {
            view.removeFromSuperview()
            view.frame = bounds
            addSubview(view)
        }
        terminal = view
        setNeedsLayout()
    }

    func release() {
        if let terminal, terminal.superview === self { terminal.removeFromSuperview() }
        terminal = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let terminal, terminal.superview === self else { return }
        terminal.frame = bounds
        if bounds.width > 1, bounds.height > 1 { TerminalHost.lastOnScreenSize = bounds.size }
    }
}

/// SwiftTerm's `TerminalView` for SwiftUI: shows a session's persistent terminal (see
/// `TerminalHost`). Bytes it wants to send and its size changes go to the session; the
/// session feeds it transport output.
struct TerminalViewRepresentable: UIViewRepresentable {
    let host: TerminalHost
    let wantsKeyboard: Bool
    /// The key row's hide-keyboard key (false: the session bar has the keyboard key).
    var hideKeyInRow = true

    func makeCoordinator() -> Coordinator { host.coordinator }

    func makeUIView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView()
        container.backgroundColor = .clear
        container.embed(host.view(hideKeyInRow: hideKeyInRow))
        context.coordinator.reattach(wanted: wantsKeyboard)
        return container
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

    func updateUIView(_ uiView: TerminalContainerView, context: Context) {
        if !host.isClosed { uiView.embed(host.view(hideKeyInRow: hideKeyInRow)) }
        context.coordinator.applyKeyboard(wantsKeyboard)
    }

    /// Off screen, not torn down: the session (and its terminal) lives on, out of sight.
    /// (Whether the keyboard was up is noted earlier, by `TerminalHost.leavingScreen`:
    /// by now the view has left the window and lost first responder.)
    static func dismantleUIView(_ uiView: TerminalContainerView, coordinator: Coordinator) {
        uiView.release()
    }

    /// SwiftTerm requires `updateUiClosed()` on permanent teardown; it returns false
    /// while the GPU still holds work, in which case it must be retried.
    static func closeWhenRendererIdle(_ view: SessionTerminalView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { closeWhenRendererIdle(view) }
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate, TerminalOutputSink, UIGestureRecognizerDelegate {
        let session: TerminalSession
        let controls: TerminalControls
        weak var view: SessionTerminalView?
        var predictions: PredictionPresenter?
        weak var find: FindController?
        var findHighlights: FindHighlightPresenter?
        weak var remoteCopy: RemoteCopyController?
        /// SwiftTerm's OSC observer, kept for OSC 52 (see RemoteCopy.swift).
        var clipboardObservation: TerminalOscObservation?

        private var keyboardWanted: Bool?
        /// What the program set as the window title (OSC 0/2), for bell notifications.
        private var terminalTitle: String?
        /// The keyboard was up when the terminal last left the screen (it comes back
        /// up with it; one the user had put away stays away).
        private var keyboardWasUp = true
        private var pinchStartSize: CGFloat = TerminalFontSize.standard
        /// The terminal rang its bell (BEL), on screen or not.
        var onBell: (() -> Void)?

        init(session: TerminalSession, controls: TerminalControls) {
            self.session = session
            self.controls = controls
        }

        /// The terminal is going off screen (another session, the hosts screen).
        func leavingScreen(keyboardUp: Bool) {
            keyboardWasUp = keyboardUp
        }

        /// The terminal is back on screen: raise the keyboard if it was up when it left
        /// (and is wanted now).
        func reattach(wanted: Bool) {
            keyboardWanted = nil
            if keyboardWasUp {
                applyKeyboard(wanted)
            } else {
                keyboardWanted = wanted
            }
        }

        // MARK: Gestures

        /// Whether the terminal had the keyboard when the tap being recognised began.
        private var focusedAtTouch = false

        func addGestures(to view: SessionTerminalView) {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            view.addGestureRecognizer(pinch)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
            // Just before SwiftTerm's own (0.7 s), which takes the keyboard to show its
            // Select / Copy menu: an open find bar closes first, so selecting works.
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.6
            press.cancelsTouchesInView = false
            press.delegate = self
            view.addGestureRecognizer(press)
        }

        /// A long press starts a selection: the find bar gives way (the selection is the
        /// way to copy what was found).
        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let find, find.isOpen else { return }
            find.close(restoreKeyboard: false)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer is UITapGestureRecognizer { focusedAtTouch = view?.isFirstResponder ?? false }
            return true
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

        /// A tap on an address printed in the output (not an OSC 8 link: SwiftTerm reports
        /// those itself, through `requestOpenLink`), along the whole line it is part of,
        /// so one that wrapped is found whole. Ignored while the program takes mouse
        /// clicks, and decided a beat later so SwiftTerm's own link wins. SwiftTerm's own
        /// tap raised the keyboard if it was down: a tap that opens the link card puts it
        /// back down (the card is what the tap was for).
        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view else { return }
            guard let head = view.terminalContentSnapshot(region: .rows(0..<0)) else { return }
            guard head.inputState.mouseMode == .off || !view.allowMouseReporting else { return }
            let scale = view.window?.screen.scale ?? UIScreen.main.scale
            let metrics = TerminalCellMetrics.measure(font: view.font, lineSpacing: view.lineSpacing, scale: scale)
            let point = gesture.location(in: view)
            // Content coordinates: buffer line i is at y = i * cellHeight.
            let row = head.capturedRange.lowerBound + Int(point.y / metrics.cellHeight)
            let col = Int(point.x / metrics.cellWidth)
            guard let link = printedLink(row: row, column: col) else { return }
            let wasFocused = focusedAtTouch
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.controls.requestOpen(link)
                if !wasFocused, self.controls.pendingLink != nil, let view = self.view, view.isFirstResponder {
                    _ = view.resignFirstResponder()
                }
            }
        }

        /// The address printed over a cell (a scroll-invariant row), read along the line
        /// the row is part of (up to 12 rows either side).
        func printedLink(row: Int, column: Int) -> TerminalLink? {
            let reach = 12
            guard let view,
                  let around = view.terminalContentSnapshot(region: .rows((row - reach)..<(row + reach + 1))),
                  let line = FindLine.containing(row: row, in: around.rows.map(FindRowText.init)),
                  let target = LinkScanner.link(in: line, row: row, column: column) else { return nil }
            return TerminalLink(target: target, fromProgram: false)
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
                if let link = LaunchOptions.link, let card = TerminalLink(target: link, fromProgram: LaunchOptions.linkFromProgram) {
                    self.controls.requestOpen(card)
                }
            }
            if let text = LaunchOptions.tapText {
                // -debugTapText: as if the first cell showing that text were tapped.
                DispatchQueue.main.asyncAfter(deadline: .now() + LaunchOptions.tapTextAfter) { [weak self] in
                    guard let self, let view = self.view,
                          let all = view.terminalContentSnapshot(region: .all) else { return }
                    let lines = FindLine.lines(of: all.rows.map(FindRowText.init))
                    guard let match = try? FindMatcher.search(lines, for: FindQuery(text: text, caseSensitive: true)).matches.last,
                          let link = self.printedLink(row: match.start.row, column: match.start.col) else { return }
                    self.controls.requestOpen(link)
                }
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
            // A menu, editor or question can temporarily disable input. A
            // user reading a full screen with the keyboard hidden should
            // still have that full screen when the panel goes away.
            if !wanted, keyboardWanted == true {
                keyboardWasUp = session.state != .running || controls.keyboardLent || view?.isFirstResponder == true
            }
            keyboardWanted = wanted
            guard !wanted || keyboardWasUp else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.keyboardWanted == wanted, let view = self.view else { return }
                if wanted { _ = view.becomeFirstResponder() } else { _ = view.resignFirstResponder() }
            }
        }

        // Rex already answers terminal queries on the server. Suppress the
        // emulator's synchronous replies, but keep keyboard and paste input.
        private var feedingRex = false

        // TerminalOutputSink
        func feed(_ data: Data) {
            guard let view else { return }
            feedingRex = session.rexPane != nil
            defer { feedingRex = false }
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
            if !feedingRex { session.userInput(Data(data)) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            find?.contentChanged()
            let bounds = source.bounds.size
            let scale = source.window?.screen.scale ?? UIScreen.main.scale
            session.terminalResized(TerminalSize(
                cols: newCols, rows: newRows,
                pixelWidth: Int(bounds.width * scale), pixelHeight: Int(bounds.height * scale)))
        }

        func setTerminalTitle(source: TerminalView, title: String) { terminalTitle = title }
        /// BEL: a session out of sight is marked for the switcher (`onBell`); feedback on
        /// screen and a notification out of sight come from SessionBell.
        func bell(source: TerminalView) {
            onBell?()
            SessionBell.shared.ring(from: session, terminalTitle: terminalTitle, view: view)
        }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            controls.workingDirectory = directory
        }
        func scrolled(source: TerminalView, position: Double) {
            predictions?.invalidate()
            findHighlights?.scrolled()
        }

        /// Called inside SwiftTerm's frame tick for every frame it draws.
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            predictions?.frameDrawn()
            findHighlights?.frameDrawn()
            find?.contentChanged()
        }

        /// An OSC 8 hyperlink was tapped: the card shows the target the program chose (not
        /// the text it showed) before anything opens.
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            guard let link = TerminalLink(target: request.link, fromProgram: request.isExplicit) else { return }
            controls.requestOpen(link)
        }

        /// OSC 52 writes arrive through `observeClipboard` instead (RemoteCopy.swift): the
        /// raw sequence, so the size limit and the setting come first.
        func clipboardCopy(source: TerminalView, content: Data) {}

        /// OSC 52 reads: the server never reads this phone's clipboard.
        func clipboardRead(source: TerminalView) -> Data? { nil }

        /// Hears OSC 52 as the terminal parses it (on SwiftTerm's own queue), and hands
        /// what it asks for to this session's remote copy on the main thread.
        func observeClipboard(of view: SessionTerminalView) {
            clipboardObservation = view.observeOscEvents { [weak self] event in
                guard event.code == 52 else { return }
                let request = OSC52.parse(event.payload)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.remoteCopy?.received(request) }
                }
            }
        }
    }
}
