import UIKit

/// The terminal's side of the find bar's keyboard (see `FindKeyboardHost`).
extension TerminalControls: FindKeyboardHost {
    var terminalHasKeyboard: Bool { view?.isFirstResponder ?? false }

    func takeLentKeyboard() -> Bool {
        let lent = keyboardLent
        keyboardLent = false
        return lent
    }

    func holdTerminalKeyboard(_ held: Bool) {
        view?.keyboardHeld = held
    }

    func giveTerminalKeyboard() {
        guard let view, view.window != nil else { return }
        _ = view.becomeFirstResponder()
    }

    /// Another panel over the terminal (the session menu, snippets) is opening: the find
    /// bar closes first, and its keyboard counts as the terminal's (true when the
    /// terminal had it before the bar opened), so the panel brings it back on close.
    func closeFindForPanel() -> Bool {
        guard let find, find.isOpen else { return false }
        return find.close(restoreKeyboard: false)
    }
}
