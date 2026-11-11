import Foundation

/// App-wide preferences, in UserDefaults. Views bind to the same keys with @AppStorage.
enum AppSettings {
    /// `PredictionMode` raw value. A launch argument `-predictionMode always` overrides
    /// it for one run (the argument domain wins over the app's saved value).
    static let predictionModeKey = "predictionMode"
    /// Bool, default off: play Clack's own key click on the accessory row (instead of
    /// the system keyboard click, which follows Settings > Sounds > Keyboard Clicks).
    static let keySoundKey = "keySound"
    /// Bool, default on: a light haptic per accessory key press.
    static let keyHapticsKey = "keyHaptics"
    /// `Palette.name` ("a" graphite, "b" slate), default graphite. A launch argument
    /// `-palette b` overrides it for one run.
    static let paletteKey = "palette"

    static func predictionMode(in defaults: UserDefaults = .standard) -> PredictionMode {
        defaults.string(forKey: predictionModeKey).flatMap(PredictionMode.init(rawValue:)) ?? .adaptive
    }

    static func setPredictionMode(_ mode: PredictionMode, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: predictionModeKey)
    }

    static func keySound(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: keySoundKey) == nil ? false : defaults.bool(forKey: keySoundKey)
    }

    static func keyHaptics(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: keyHapticsKey) == nil ? true : defaults.bool(forKey: keyHapticsKey)
    }
}

/// The version Settings shows: "1.0 (1)", marketing version and build.
struct AppVersion: Equatable, CustomStringConvertible {
    var marketing: String
    var build: String

    init(marketing: String, build: String) {
        self.marketing = marketing
        self.build = build
    }

    init(info: [String: Any]) {
        marketing = info["CFBundleShortVersionString"] as? String ?? "?"
        build = info["CFBundleVersion"] as? String ?? "?"
    }

    static var current: AppVersion { AppVersion(info: Bundle.main.infoDictionary ?? [:]) }

    var description: String { "\(marketing) (\(build))" }
}
