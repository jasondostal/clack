import Foundation

/// Byte encodings for the keys on the accessory row. Pure functions so they can
/// be unit tested without a terminal view.
enum KeyMapping {
    static let escape: [UInt8] = [0x1b]
    static let tab: [UInt8] = [0x09]

    /// What a key produces while the sticky ctrl modifier is on, following the
    /// xterm / kitty conventions: ctrl+letter = letter & 0x1f, ctrl+@/space/2 = NUL,
    /// ctrl+[ = ESC, ctrl+\ = FS, ctrl+] = GS, ctrl+^ = RS, ctrl+_ or / = US,
    /// ctrl+? = DEL. Returns nil for anything with no control form, in which case
    /// the text is sent unmodified.
    static func control(_ text: String) -> [UInt8]? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 1, scalars[0].isASCII else { return nil }
        let value = UInt8(scalars[0].value)
        switch value {
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            return [value - 0x60]
        case UInt8(ascii: "A")...UInt8(ascii: "Z"):
            return [value - 0x40]
        case UInt8(ascii: "@"), UInt8(ascii: " "), UInt8(ascii: "2"):
            return [0x00]
        case UInt8(ascii: "["), UInt8(ascii: "3"):
            return [0x1b]
        case UInt8(ascii: "\\"), UInt8(ascii: "4"):
            return [0x1c]
        case UInt8(ascii: "]"), UInt8(ascii: "5"):
            return [0x1d]
        case UInt8(ascii: "^"), UInt8(ascii: "6"):
            return [0x1e]
        case UInt8(ascii: "_"), UInt8(ascii: "/"), UInt8(ascii: "7"):
            return [0x1f]
        case UInt8(ascii: "?"), UInt8(ascii: "8"):
            return [0x7f]
        default:
            return nil
        }
    }

    /// The symbol keys on the accessory row, in order: the ones that take two or
    /// three taps (or a long press) on the iOS keyboard.
    static let symbols: [String] = [
        "|", "/", "~", "-", "_", "`", "\\", "*", "&", "$",
        "<", ">", "{", "}", "[", "]", "(", ")", ";", ":", "'", "\"", "=", "#", "!", "%", "^",
    ]
}
