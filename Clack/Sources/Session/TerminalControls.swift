import Foundation
import SwiftTerm
import SwiftUI
import UIKit

/// What a paste will do, decided before it is sent: text with a line break can run
/// commands the moment it lands in a shell, so it is shown first and sent only when
/// confirmed. Single-line text goes straight through. SwiftTerm wraps the paste in
/// bracketed-paste markers when the program asked for them.
enum PasteGuard {
    static func needsConfirmation(_ text: String) -> Bool {
        text.contains { $0.isNewline }
    }

    /// Lines as the shell would see them (a trailing line break doesn't start a line).
    static func lines(_ text: String) -> [String] {
        var parts = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        return parts
    }

    /// "3 lines, 120 characters".
    static func summary(_ text: String) -> String {
        let count = lines(text).count
        return "\(count) line\(count == 1 ? "" : "s"), \(text.count) character\(text.count == 1 ? "" : "s")"
    }

    /// Up to `limit` lines for the confirmation, then "… and N more lines".
    static func preview(_ text: String, limit: Int = 6) -> [String] {
        let all = lines(text).map { $0.isEmpty ? " " : $0 }
        guard all.count > limit else { return all }
        let rest = all.count - limit
        return Array(all.prefix(limit)) + ["… and \(rest) more line\(rest == 1 ? "" : "s")"]
    }
}

/// Which links are offered for opening, and where they are in a row of the terminal.
enum LinkDetector {
    static let openableSchemes: Set<String> = ["http", "https", "mailto"]

    /// A link the terminal reported (an OSC 8 hyperlink), if it is one we open.
    static func openableURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              openableSchemes.contains(scheme) else { return nil }
        if scheme != "mailto", url.host?.isEmpty ?? true { return nil }
        return url
    }

    /// The web or mail URL printed across `column` of a row, given each cell's text (""
    /// for the second half of a wide character, " " for blank). The terminal itself
    /// looks along wrapped lines (`LinkScanner.link(in:row:column:)`) and offers other
    /// schemes for copying; this is the one-row form.
    static func url(inCells cells: [String], at column: Int) -> URL? {
        guard column >= 0, column < cells.count else { return nil }
        let snapshot = cells.enumerated().map { index, text in
            TerminalCellSnapshot(text: text, width: text.isEmpty ? 0 : (index + 1 < cells.count && cells[index + 1].isEmpty ? 2 : 1),
                                 attribute: Attribute.empty)
        }
        let line = FindLine(rows: [FindRowText(row: 0, isWrapped: false, cells: snapshot)])
        return LinkScanner.link(in: line, row: 0, column: column).flatMap(openableURL)
    }
}

/// The terminal's text size readout while pinching: points and the grid it gives.
struct FontReadout: Equatable {
    var size: CGFloat
    var cols: Int
    var rows: Int
}

/// The SwiftUI screen's handle on the terminal view: paste (with the multi-line
/// question), link opening, the pinch readout, and the keyboard.
@MainActor
final class TerminalControls: ObservableObject {
    weak var view: SessionTerminalView?

    /// Held only while the local editor is on screen.
    @Published var composition: TerminalComposition?
    /// Multi-line text waiting for "Paste".
    @Published var pendingPaste: String?
    /// A tapped link waiting on the link card (Open, Copy).
    @Published var pendingLink: TerminalLink?
    /// Shown while pinching (and a moment after).
    @Published private(set) var readout: FontReadout?
    @Published private(set) var keyboardShown = false
    /// The working directory the shell last reported (OSC 7), as reported: Files
    /// starts there.
    var workingDirectory: String?
    /// A panel over the terminal (the session menu) put the keyboard away and means to
    /// bring it back: leaving the session meanwhile counts it as up.
    var keyboardLent = false
    /// The session's find bar (it borrows the keyboard while open).
    weak var find: FindController?
    private var readoutHide: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        // Switching terminals can resign first responder inside a SwiftUI
        // update. Publish the keyboard change on the next turn of the main queue.
        observers.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                if self?.keyboardShown != true { self?.keyboardShown = true }
            }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                if self?.keyboardShown != false { self?.keyboardShown = false }
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// After a sheet's own text field has released focus, the terminal
    /// needs to become first responder again, including with hardware keys.
    func restoreKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.view, view.window != nil else { return }
            _ = view.becomeFirstResponder()
        }
    }

    // MARK: Paste

    /// Text to paste (the paste key, or the terminal's own Paste): asks first when it
    /// has more than one line.
    func paste(_ text: String) {
        guard !text.isEmpty else { return }
        if PasteGuard.needsConfirmation(text) {
            pendingPaste = text
        } else {
            sendPaste(text)
        }
    }

    /// Whether the program asked for bracketed paste (a shell then won't run lines
    /// as they arrive).
    var bracketedPaste: Bool {
        view?.terminalContentSnapshot(region: .viewport)?.inputState.bracketedPasteMode ?? false
    }

    /// Sends it now (SwiftTerm brackets it if the program asked for that).
    func sendPaste(_ text: String) {
        guard let view else { return }
        view.pasteText(text)
    }

    // MARK: Links

    /// Shows the link card for `link`, unless a card is already up (SwiftTerm reports a
    /// tapped OSC 8 link first; the printed text under it then waits its turn and is dropped).
    func requestOpen(_ link: TerminalLink) {
        guard pendingLink == nil, pendingPaste == nil else { return }
        pendingLink = link
    }

    // MARK: Text size

    func showReadout(_ readout: FontReadout, hideAfter: TimeInterval?) {
        readoutHide?.cancel()
        self.readout = readout
        guard let hideAfter else { return }
        let work = DispatchWorkItem { [weak self] in self?.readout = nil }
        readoutHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
    }

    // MARK: Keyboard

    func toggleKeyboard() {
        if let find, find.isOpen {
            find.toggleFieldFocus()
            return
        }
        guard let view else { return }
        if view.isFirstResponder { _ = view.resignFirstResponder() } else { _ = view.becomeFirstResponder() }
    }
}

/// The paste key: the system paste control (no "Allow paste?" prompt, since the user
/// tapped a control the system draws), in the theme's colours. What it pastes goes
/// through `TerminalControls.paste`, so several lines ask first.
struct PasteKey: UIViewRepresentable {
    let controls: TerminalControls
    let palette: Palette

    func makeCoordinator() -> PasteTarget { PasteTarget() }

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .medium
        configuration.baseBackgroundColor = palette.raised.uiColor
        configuration.baseForegroundColor = palette.text.uiColor
        let control = UIPasteControl(configuration: configuration)
        context.coordinator.controls = controls
        control.target = context.coordinator
        control.accessibilityLabel = "Paste"
        return control
    }

    func updateUIView(_ uiView: UIPasteControl, context: Context) {
        context.coordinator.controls = controls
    }

    /// Receives the paste control's text.
    final class PasteTarget: UIView {
        weak var controls: TerminalControls?

        override init(frame: CGRect) {
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ["public.utf8-plain-text", "public.plain-text", "public.text"])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                DispatchQueue.main.async { self?.controls?.paste(text) }
            }
        }
    }
}
