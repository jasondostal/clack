import Foundation
import SwiftTerm

/// The terminal's own colours for a theme: the 16 ANSI colours plus the default
/// foreground and background, the cursor and the selection.
///
/// Tuned per theme instead of SwiftTerm's defaults on pure black: Graphite's are warm
/// (paper-white text on a brown-black screen), Slate's cool. Every colour except
/// ANSI black reaches 4.5:1 on the background, so text in any of them is readable,
/// and each keeps its name's hue (red is red) so programs' colour cues still read.
/// Checked in `TerminalSchemeTests`.
struct TerminalScheme: Equatable {
    /// black, red, green, yellow, blue, magenta, cyan, white, then the bright eight.
    let ansi: [RGB]
    let foreground: RGB
    let background: RGB
    let cursor: RGB
    /// Text inside the block cursor.
    let cursorText: RGB
    let selection: RGB

    static let names = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]

    /// "red", "bright red", …
    static func name(_ index: Int) -> String {
        (index >= 8 ? "bright " : "") + names[index % 8]
    }

    static let graphite = TerminalScheme(
        ansi: [
            RGB(0x2C2824), RGB(0xEE6258), RGB(0x9DC46C), RGB(0xE3B552),
            RGB(0x6EA6E0), RGB(0xCF8BC3), RGB(0x68C4B4), RGB(0xCDC5B8),
            RGB(0x8A8277), RGB(0xFF8170), RGB(0xB9DC88), RGB(0xF6CF6E),
            RGB(0x92C0F2), RGB(0xE5A9D8), RGB(0x8ADCCD), RGB(0xF7F1E8),
        ],
        foreground: RGB(0xE8E1D6), background: RGB(0x12100E),
        cursor: RGB(0xFF6A2C), cursorText: RGB(0x1A0D06), selection: RGB(0x55392A))

    static let slate = TerminalScheme(
        ansi: [
            RGB(0x26303C), RGB(0xF0717A), RGB(0x7DCB8C), RGB(0xE3C07A),
            RGB(0x5FAEF0), RGB(0xCF8FE8), RGB(0x52C3D8), RGB(0xC2CCD7),
            RGB(0x7C8DA3), RGB(0xFF8E96), RGB(0x9FE2AB), RGB(0xF5D69A),
            RGB(0x8CC9FF), RGB(0xE3B3F6), RGB(0x82DDEC), RGB(0xF1F5FA),
        ],
        foreground: RGB(0xDCE5EE), background: RGB(0x0D1218),
        cursor: RGB(0x5CB2FF), cursorText: RGB(0x06121F), selection: RGB(0x234363))
}

extension RGB {
    /// Hue in degrees (0..<360) and HSV saturation, for "red is still red" checks.
    var hueAndSaturation: (hue: Double, saturation: Double) {
        let maxC = max(red, green, blue), minC = min(red, green, blue)
        let delta = maxC - minC
        guard delta > 0 else { return (0, 0) }
        var hue: Double
        if maxC == red {
            hue = 60 * ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
        } else if maxC == green {
            hue = 60 * ((blue - red) / delta + 2)
        } else {
            hue = 60 * ((red - green) / delta + 4)
        }
        if hue < 0 { hue += 360 }
        return (hue, delta / maxC)
    }
}

extension RGB {
    /// As SwiftTerm's 16-bit-per-channel colour.
    var terminalColor: SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16((hex >> 16) & 0xFF) * 257,
                        green: UInt16((hex >> 8) & 0xFF) * 257,
                        blue: UInt16(hex & 0xFF) * 257)
    }
}
