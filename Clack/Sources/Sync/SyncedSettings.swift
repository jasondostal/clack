import Foundation

/// The settings that follow the user to their other devices. Everything else in
/// UserDefaults stays on the device: the sync switches themselves, sync bookkeeping,
/// launch-argument and debug values.
enum SyncedSettings {
    enum Kind { case bool, double, string }

    struct Setting {
        let key: String
        let kind: Kind
    }

    static let all: [Setting] = [
        Setting(key: AppSettings.paletteKey, kind: .string),
        Setting(key: TerminalFontSize.key, kind: .double),
        Setting(key: AppSettings.keySoundKey, kind: .bool),
        Setting(key: AppSettings.keyHapticsKey, kind: .bool),
        Setting(key: AppSettings.predictionModeKey, kind: .string),
    ]

    static func setting(_ key: String) -> Setting? { all.first { $0.key == key } }

    /// A stored value as a `SettingValue` of the setting's kind (nil if it isn't one).
    static func value(_ raw: Any?, kind: Kind) -> SettingValue? {
        switch (kind, raw) {
        case (.bool, let number as NSNumber): return .bool(number.boolValue)
        case (.double, let number as NSNumber): return number.doubleValue.isFinite ? .double(number.doubleValue) : nil
        case (.string, let text as String): return .string(text)
        default: return nil
        }
    }

    static func matches(_ value: SettingValue, kind: Kind) -> Bool {
        switch (value, kind) {
        case (.bool, .bool), (.double, .double), (.string, .string): return true
        default: return false
        }
    }

    static func raw(_ value: SettingValue) -> Any {
        switch value {
        case .bool(let b): return b
        case .double(let d): return d
        case .string(let s): return s
        }
    }
}

/// Where synced settings are read and written.
protocol SettingsBackend: AnyObject {
    /// The value saved on this device, never a launch-argument override (screenshot
    /// runs pass `-palette b`, which must not be pushed to the user's other devices).
    func savedValue(forKey key: String) -> Any?
    func save(_ value: Any, forKey key: String)
}

final class UserDefaultsSettings: SettingsBackend {
    let defaults: UserDefaults
    private let domain: String

    /// `domain` is the defaults' persistent domain: the bundle id for `.standard`, the
    /// suite name for a suite.
    init(defaults: UserDefaults = .standard, domain: String = Bundle.main.bundleIdentifier ?? "dev.ducktyping.clack") {
        self.defaults = defaults
        self.domain = domain
    }

    func savedValue(forKey key: String) -> Any? {
        defaults.persistentDomain(forName: domain)?[key]
    }

    func save(_ value: Any, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}
