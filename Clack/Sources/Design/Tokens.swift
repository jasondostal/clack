import SwiftUI
import UIKit

// Design tokens: one place for spacing, radii, elevation, motion, type and haptics.
// Colours are in Palette.swift.

/// Spacing on a 4 pt grid.
enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 28
    /// Side margin of full-width content.
    static let gutter: CGFloat = 16
}

/// Corner radii. Nested shapes step down so inner corners stay concentric.
enum Radius {
    /// Keycaps on the accessory row.
    static let key: CGFloat = 7
    /// Badges.
    static let badge: CGFloat = 5
    /// Text fields, buttons, choice tiles.
    static let control: CGFloat = 11
    /// Cards.
    static let card: CGFloat = 16
    /// Panels floating over the terminal (connecting, ended).
    static let panel: CGFloat = 20
}

/// Depth is drawn, not blurred: a darker lip under a raised thing, a one-pixel lighter
/// top edge. No shadows that would be re-rendered while typing.
enum Elevation {
    /// How far a keycap stands above its lip; also how far it travels when pressed.
    static let keyTravel: CGFloat = 3
    /// The lip under cards and primary buttons.
    static let lip: CGFloat = 2
    static let hairline: CGFloat = 1
}

/// Durations, in seconds. Reduce Motion drops movement (colour changes stay).
enum Motion {
    /// A key or button going down: immediate (feels like a switch, not an animation).
    static let press: Double = 0
    /// Coming back up.
    static let release: Double = 0.09
    /// Panels and state changes.
    static let state: Double = 0.22
    /// Key repeat: first repeat after `repeatDelay`, then every `repeatInterval`.
    static let repeatDelay: Double = 0.40
    static let repeatInterval: Double = 0.065

    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// A SwiftUI animation, or none under Reduce Motion.
    static func animation(_ duration: Double = state, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: duration)
    }
}

/// Type. SF for prose (Dynamic Type text styles); JetBrains Mono NL (bundled, no
/// ligatures, so every cell is one glyph) for the terminal and for data: hostnames,
/// commands, badges, key legends.
enum Typeface {
    enum Weight: String {
        case regular = "Regular", medium = "Medium", semibold = "SemiBold", bold = "Bold"
    }

    static func monoName(_ weight: Weight) -> String { "JetBrainsMonoNL-" + weight.rawValue }

    /// The terminal font. Falls back to the system monospaced font if the bundled one is missing.
    static func terminal(size: CGFloat) -> UIFont {
        UIFont(name: monoName(.regular), size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Fixed-size mono for UIKit (key legends: they size with the key, not with Dynamic Type).
    static func monoUI(_ size: CGFloat, _ weight: Weight = .regular) -> UIFont {
        UIFont(name: monoName(weight), size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Mono that scales with Dynamic Type, anchored to a text style.
    static func mono(_ size: CGFloat, _ weight: Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(monoName(weight), size: size, relativeTo: style)
    }
}

/// Haptics, gated by the app setting. Generators are kept and prepared so the first
/// tap isn't late.
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let notice = UINotificationFeedbackGenerator()

    static var enabled: Bool { AppSettings.keyHaptics() }

    /// About to press (touch-down on something that will fire): warm the engine.
    static func prepare() {
        guard enabled else { return }
        light.prepare()
    }

    /// One key press.
    static func key() {
        guard enabled else { return }
        light.impactOccurred(intensity: 0.7)
        light.prepare()
    }

    /// A held key starting to repeat (once per hold).
    static func repeatStarted() {
        guard enabled else { return }
        soft.impactOccurred(intensity: 0.5)
    }

    /// A modifier latching or unlatching.
    static func latch() {
        guard enabled else { return }
        rigid.impactOccurred(intensity: 0.8)
    }

    /// Something can't be done yet (Save with problems in the form).
    static func warning() {
        guard enabled else { return }
        notice.notificationOccurred(.warning)
    }
}
