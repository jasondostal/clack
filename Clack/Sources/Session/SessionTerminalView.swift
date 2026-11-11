import SwiftTerm
import UIKit

/// SwiftTerm's iOS terminal view, plus the sticky ctrl modifier driven by our
/// accessory row. Hardware keyboards are handled by SwiftTerm itself
/// (`pressesBegan`): ctrl+key, arrows, esc and tab arrive already encoded.
final class SessionTerminalView: TerminalView {
    /// Set by the accessory row's ctrl key; the next typed character is sent as
    /// its control code, then this clears itself.
    var stickyControl = false {
        didSet {
            if oldValue != stickyControl { onStickyControlChange?(stickyControl) }
        }
    }
    var onStickyControlChange: ((Bool) -> Void)?

    /// Soft keyboard and hardware-keyboard text both arrive here.
    override func insertText(_ text: String) {
        if stickyControl {
            stickyControl = false
            if let bytes = KeyMapping.control(text) {
                send(bytes)
                return
            }
        }
        super.insertText(text)
    }

    /// Accessory-row symbol: honours sticky ctrl, otherwise sends the text as is.
    func typeFromAccessory(_ text: String) {
        if stickyControl {
            stickyControl = false
            if let bytes = KeyMapping.control(text) {
                send(bytes)
                return
            }
        }
        send(txt: text)
    }
}
