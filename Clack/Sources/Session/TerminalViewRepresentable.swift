import ClackTransport
import SwiftTerm
import SwiftUI
import UIKit

/// SwiftTerm's `TerminalView` for SwiftUI. Bytes it wants to send and its size
/// changes go to the session; the session feeds it transport output.
struct TerminalViewRepresentable: UIViewRepresentable {
    let session: TerminalSession
    let wantsKeyboard: Bool

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> SessionTerminalView {
        // Start at a 1x1 grid so the first real layout always reports a size change.
        var options = TerminalOptions.default
        options.cols = 1
        options.rows = 1
        options.scrollback = 10_000
        options.termName = "xterm-256color"
        let view = SessionTerminalView(frame: .zero,
                                       font: Typeface.terminal(size: LaunchOptions.fontSize),
                                       options: options)
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        view.caretColor = Palette.current.accent.uiColor
        view.keyboardAppearance = .dark
        view.optionAsMetaKey = true
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no

        let accessory = KeyAccessoryView(terminal: view)
        view.inputAccessoryView = accessory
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
        context.coordinator.predictions = PredictionPresenter(terminalView: view, session: session)
        session.attach(context.coordinator)

        context.coordinator.applyKeyboard(wantsKeyboard)
        return view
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
    final class Coordinator: NSObject, TerminalViewDelegate, TerminalOutputSink {
        let session: TerminalSession
        weak var view: SessionTerminalView?
        var predictions: PredictionPresenter?

        private var keyboardWanted: Bool?

        init(session: TerminalSession) { self.session = session }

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

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {
            predictions?.invalidate()
        }

        /// Called inside SwiftTerm's frame tick for every frame it draws.
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            predictions?.frameDrawn()
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = text
            }
        }
    }
}
