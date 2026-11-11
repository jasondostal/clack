import SwiftTerm
import UIKit

/// SwiftTerm's iOS terminal view, plus the sticky ctrl modifier driven by our
/// accessory row. Hardware keyboards are handled by SwiftTerm itself
/// (`pressesBegan`): ctrl+key, arrows, esc and tab arrive already encoded.
final class SessionTerminalView: TerminalView {
    /// Set by the accessory row's ctrl key: one-shot (the next typed character is sent
    /// as its control code, then it clears) or locked (every character, until ctrl is
    /// tapped again).
    var controlLatch = ControlLatch() {
        didSet {
            if oldValue.state != controlLatch.state { onControlLatchChange?(controlLatch.state) }
        }
    }
    var onControlLatchChange: ((ControlLatch.State) -> Void)?
    /// Multi-line text from the terminal's own Paste (edit menu, hardware cmd-V):
    /// handed over to be confirmed instead of being sent at once.
    var onMultilinePaste: ((String) -> Void)?
    /// Set while the find bar has the keyboard: the terminal doesn't take it back (a tap,
    /// the session coming back on screen) until the bar closes.
    var keyboardHeld = false

    override func becomeFirstResponder() -> Bool {
        guard !keyboardHeld else { return false }
        return super.becomeFirstResponder()
    }

    override func paste(_ sender: Any?) {
        if let onMultilinePaste, let text = UIPasteboard.general.string, PasteGuard.needsConfirmation(text) {
            onMultilinePaste(text)
            return
        }
        super.paste(sender)
    }

    /// Soft keyboard and hardware-keyboard text both arrive here.
    override func insertText(_ text: String) {
        if sendAsControl(text) { return }
        super.insertText(text)
    }

    /// Accessory-row symbol: honours sticky ctrl, otherwise sends the text as is.
    func typeFromAccessory(_ text: String) {
        if sendAsControl(text) { return }
        send(txt: text)
    }

    /// With ctrl latched, sends `text` as its control code (true), or just uses up a
    /// one-shot ctrl on a key with no control form (false: send it as is).
    private func sendAsControl(_ text: String) -> Bool {
        guard controlLatch.isActive else { return false }
        controlLatch.consumed()
        guard let bytes = KeyMapping.control(text) else { return false }
        send(bytes)
        return true
    }
}
