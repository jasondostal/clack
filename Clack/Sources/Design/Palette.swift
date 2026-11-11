import SwiftUI
import UIKit

/// An sRGB colour from a hex literal, usable from SwiftUI and UIKit, and measurable
/// (WCAG relative luminance and contrast) so palettes can be checked in tests.
struct RGB: Equatable, CustomStringConvertible {
    let hex: UInt32

    init(_ hex: UInt32) { self.hex = hex }

    var red: Double { Double((hex >> 16) & 0xFF) / 255 }
    var green: Double { Double((hex >> 8) & 0xFF) / 255 }
    var blue: Double { Double(hex & 0xFF) / 255 }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: 1) }
    var cgColor: CGColor { uiColor.cgColor }

    var description: String { String(format: "#%06X", hex) }

    /// WCAG 2.x relative luminance.
    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, 1...21.
    func contrast(with other: RGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// The app's colours. Everything outside the terminal's own cells draws from here.
///
/// Two candidates while the owner compares them (`-palette a|b`):
/// - A, graphite: warm near-black greys, a red-orange signal accent (the contrasting
///   Esc keycap of a good mechanical board).
/// - B, slate: deep blue-grey, a cool sky-blue accent.
///
/// Status colours (live / stalled / error) are always paired with a shape or a word;
/// colour alone never carries the state.
struct Palette: Equatable {
    let name: String
    /// Screen background behind cards.
    let canvas: RGB
    /// Cards and panels.
    let surface: RGB
    /// Inputs, keycaps on panels, pressed rows.
    let raised: RGB
    /// Hairlines and outlines.
    let stroke: RGB
    let text: RGB
    let textSecondary: RGB
    /// Placeholders and the least important labels (still AA on canvas, surface and raised).
    let textTertiary: RGB
    let accent: RGB
    /// Text and icons on an accent fill.
    let onAccent: RGB
    let live: RGB
    let stalled: RGB
    let error: RGB
    /// The accessory row's plate (the keyboard case the caps sit in).
    let plate: RGB
    /// Recessed channel the scrolling symbol keys sit in.
    let well: RGB
    /// Keycaps: face, the brighter top edge, and the darker lip (the cap's side wall).
    let cap: RGB
    let capHighlight: RGB
    let capLip: RGB
    /// Modifier keycaps (esc, ctrl, tab, hide): a darker colourway, as on a real board.
    let modifierCap: RGB
    let modifierLip: RGB
    let capLegend: RGB
    /// The terminal's colours (and the session bar's background).
    let terminal: TerminalScheme

    static let graphite = Palette(
        name: "a",
        canvas: RGB(0x121110), surface: RGB(0x1C1A18), raised: RGB(0x272421), stroke: RGB(0x3A3631),
        text: RGB(0xEEEAE3), textSecondary: RGB(0xADA69C), textTertiary: RGB(0x968F85),
        accent: RGB(0xFF6A2C), onAccent: RGB(0x1A0D06),
        live: RGB(0x5BD08F), stalled: RGB(0xEED34C), error: RGB(0xFF5C93),
        plate: RGB(0x161412), well: RGB(0x0E0D0C),
        cap: RGB(0x3A3632), capHighlight: RGB(0x5E5852), capLip: RGB(0x26231F),
        modifierCap: RGB(0x2A2724), modifierLip: RGB(0x1D1A18), capLegend: RGB(0xF2EEE8),
        terminal: .graphite)

    static let slate = Palette(
        name: "b",
        canvas: RGB(0x0E1318), surface: RGB(0x161D25), raised: RGB(0x1F2832), stroke: RGB(0x304050),
        text: RGB(0xE6EDF3), textSecondary: RGB(0x9DABBB), textTertiary: RGB(0x8795A5),
        accent: RGB(0x5CB2FF), onAccent: RGB(0x06121F),
        live: RGB(0x4FD18B), stalled: RGB(0xF2B84B), error: RGB(0xFF6B6B),
        plate: RGB(0x111820), well: RGB(0x0A0E13),
        cap: RGB(0x2F3B4A), capHighlight: RGB(0x50627A), capLip: RGB(0x1D2631),
        modifierCap: RGB(0x222C38), modifierLip: RGB(0x161E27), capLegend: RGB(0xEAF1F7),
        terminal: .slate)

    static let all = [graphite, slate]

    /// What the Settings screen calls each palette.
    var title: String { name == "b" ? "Slate" : "Graphite" }
    var detail: String {
        name == "b" ? "Cool blue-grey with a sky-blue accent." : "Warm near-black with an orange accent."
    }

    static func named(_ name: String?) -> Palette {
        switch name?.lowercased() {
        case "b", "slate": return .slate
        default: return .graphite
        }
    }

    /// The theme picked last (set by `ThemeStore`); before that, the saved setting,
    /// or `-palette a|b` for one run; Graphite if unset.
    nonisolated(unsafe) static var selected: Palette?

    /// The user's theme, for UIKit views built inside a session. SwiftUI views read
    /// `@Environment(\.palette)` instead, so a theme change redraws them in place.
    static var current: Palette { selected ?? named(UserDefaults.standard.string(forKey: AppSettings.paletteKey)) }

    /// Pairs of (text, background) that carry body text somewhere in the app, with
    /// the minimum contrast each must meet (WCAG AA: 4.5 body text, 3 large text and
    /// UI components).
    var textPairs: [(name: String, fg: RGB, bg: RGB, minimum: Double)] {
        var pairs: [(String, RGB, RGB, Double)] = []
        for (bgName, bg) in [("canvas", canvas), ("surface", surface), ("raised", raised)] {
            pairs.append(("text/\(bgName)", text, bg, 4.5))
            pairs.append(("textSecondary/\(bgName)", textSecondary, bg, 4.5))
            pairs.append(("textTertiary/\(bgName)", textTertiary, bg, 4.5))
            pairs.append(("accent/\(bgName)", accent, bg, 4.5))
            pairs.append(("live/\(bgName)", live, bg, 4.5))
            pairs.append(("stalled/\(bgName)", stalled, bg, 4.5))
            pairs.append(("error/\(bgName)", error, bg, 4.5))
        }
        pairs.append(("onAccent/accent", onAccent, accent, 4.5))
        // The changed-host-key banner: dark legend on the error colour.
        pairs.append(("canvas/error (key changed banner)", canvas, error, 4.5))
        // The safe keycap ("Don't connect"): canvas legend on a text-coloured cap.
        pairs.append(("canvas/text (safe keycap)", canvas, text, 4.5))
        pairs.append(("legend/cap", capLegend, cap, 4.5))
        pairs.append(("legend/modifierCap", capLegend, modifierCap, 4.5))
        pairs.append(("accent/modifierCap (esc legend)", accent, modifierCap, 4.5))
        pairs.append(("onAccent/accent (latched ctrl)", onAccent, accent, 4.5))
        // The session bar sits on the terminal background: status glyphs, the title,
        // the prediction bolt (accent when covering).
        let screen = terminal.background
        pairs.append(("live/terminal", live, screen, 3))
        pairs.append(("stalled/terminal", stalled, screen, 3))
        pairs.append(("error/terminal", error, screen, 3))
        pairs.append(("accent/terminal", accent, screen, 3))
        pairs.append(("text/terminal", text, screen, 4.5))
        pairs.append(("textSecondary/terminal", textSecondary, screen, 4.5))
        pairs.append(("textTertiary/terminal", textTertiary, screen, 3))
        return pairs.map { (name: $0.0, fg: $0.1, bg: $0.2, minimum: $0.3) }
    }
}

extension Color {
    /// The current palette, for SwiftUI views.
    static var palette: Palette { .current }
}
