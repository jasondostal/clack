import Foundation

/// App-wide preferences, in UserDefaults. Views bind to the same keys with @AppStorage.
enum AppSettings {
    /// `PredictionMode` raw value. A launch argument `-predictionMode always` overrides
    /// it for one run (the argument domain wins over the app's saved value).
    static let predictionModeKey = "predictionMode"

    static func predictionMode(in defaults: UserDefaults = .standard) -> PredictionMode {
        defaults.string(forKey: predictionModeKey).flatMap(PredictionMode.init(rawValue:)) ?? .adaptive
    }

    static func setPredictionMode(_ mode: PredictionMode, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: predictionModeKey)
    }
}
