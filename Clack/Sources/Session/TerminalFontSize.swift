import CoreGraphics
import Foundation

/// The terminal's text size: whole points between `minimum` and `maximum`, saved for
/// the app. Pinching the terminal changes it; so does Settings.
enum TerminalFontSize {
    static let minimum: CGFloat = 9
    static let maximum: CGFloat = 28
    static let standard: CGFloat = 13
    static let key = "terminalFontSize"

    /// Whole points, within range. Non-finite values give the standard size.
    static func clamp(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return standard }
        return min(max(size.rounded(), minimum), maximum)
    }

    /// The size a pinch has reached: the size it started at times the pinch scale.
    static func pinched(from start: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0 else { return clamp(start) }
        return clamp(start * scale)
    }

    static func saved(in defaults: UserDefaults = .standard) -> CGFloat {
        let value = defaults.double(forKey: key)
        return value > 0 ? clamp(CGFloat(value)) : standard
    }

    static func save(_ size: CGFloat, in defaults: UserDefaults = .standard) {
        defaults.set(Double(clamp(size)), forKey: key)
    }

    /// The size a session starts at: `-debugFontSize` for one run, else the saved one.
    static func initial(in defaults: UserDefaults = .standard) -> CGFloat {
        #if DEBUG
        if let debug = LaunchOptions.debugFontSize { return clamp(debug) }
        #endif
        return saved(in: defaults)
    }
}
