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

    /// The URL printed across `column` of a row, given each cell's text ("" for the
    /// second half of a wide character, " " for blank).
    static func url(inCells cells: [String], at column: Int) -> URL? {
        guard column >= 0, column < cells.count else { return nil }
        var text = ""
        var offsets: [Int] = []
        for cell in cells {
            offsets.append(text.utf16.count)
            text += cell
        }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let target = offsets[column]
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            guard NSLocationInRange(target, match.range), let url = match.url else { continue }
            // Only what is actually printed: the detector turns "example.com" into
            // http://example.com; take the printed text and require a scheme in it.
            let printed = (text as NSString).substring(with: match.range)
            guard printed.contains("://") || printed.lowercased().hasPrefix("mailto:") else { continue }
            return openableURL(url.absoluteString)
        }
        return nil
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

    /// Multi-line text waiting for "Paste".
    @Published var pendingPaste: String?
    /// A tapped link waiting for "Open".
    @Published var pendingLink: URL?
    /// Shown while pinching (and a moment after).
    @Published private(set) var readout: FontReadout?
    @Published private(set) var keyboardShown = false
    /// The working directory the shell last reported (OSC 7), as reported: Files
    /// starts there.
    var workingDirectory: String?
    /// A panel over the terminal (the session menu) put the keyboard away and means to
    /// bring it back: leaving the session meanwhile counts it as up.
    var keyboardLent = false
    private var readoutHide: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardShown = true }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardShown = false }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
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

    func requestOpen(_ url: URL) {
        guard pendingLink == nil, pendingPaste == nil else { return }
        pendingLink = url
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
