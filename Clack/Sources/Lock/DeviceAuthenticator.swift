import Foundation
import LocalAuthentication

extension AppSettings {
    /// Bool, default off: require Face ID / Touch ID / the passcode to open Clack. Per
    /// device (not in `SyncedSettings`), and read from the saved value only: a launch
    /// argument can't turn it off.
    static let appLockKey = "appLock"
    /// `LockGrace` raw value (seconds), default one minute. Per device.
    static let appLockGraceKey = "appLockGrace"

    static func appLock(in settings: SettingsBackend) -> Bool {
        (settings.savedValue(forKey: appLockKey) as? NSNumber)?.boolValue ?? false
    }

    static func appLockGrace(in settings: SettingsBackend) -> LockGrace {
        (settings.savedValue(forKey: appLockGraceKey) as? NSNumber).flatMap { LockGrace(rawValue: $0.intValue) } ?? .standard
    }
}

/// The device's own Face ID / Touch ID / Optic ID, with the passcode as fallback.
@MainActor
final class DeviceAuthenticator: LockAuthenticator {
    func availability() -> LockAvailability {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if (error as? LAError)?.code == .passcodeNotSet { return .noPasscode }
            return .unavailable(error?.localizedDescription ?? "This iPhone can't confirm it's you.")
        }
        // Name the biometry only if it's set up (or merely locked out); otherwise the
        // passcode is what will be asked for.
        var biometryError: NSError?
        let biometry = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &biometryError)
            || (biometryError as? LAError)?.code == .biometryLockout
        guard biometry else { return .available(.passcode) }
        switch context.biometryType {
        case .faceID: return .available(.faceID)
        case .touchID: return .available(.touchID)
        case .opticID: return .available(.opticID)
        default: return .available(.passcode)
        }
    }

    func authenticate(reason: String) async -> LockAuthResult {
        let context = LAContext()
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) ? .success : .cancelled
        } catch let error as LAError {
            return Self.result(for: error.code, message: error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    static func result(for code: LAError.Code, message: String) -> LockAuthResult {
        switch code {
        case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
        case .biometryLockout: return .lockout
        case .passcodeNotSet: return .noPasscode
        case .notInteractive: return .notInteractive
        default: return .failed(message)
        }
    }
}

#if DEBUG
/// Screenshots and simulator runs (the simulator has no passcode): a stand-in device.
///
///     -debugLock YES                          App Lock on for this run (not saved): the
///                                             app opens locked
///     -debugLockDevice faceID|touchID|opticID|passcode|noPasscode
///                                             what the device unlocks with (default faceID)
///     -debugLockResult success|cancel|lockout|hold
///                                             what an unlock answers, after ~0.6 s (default
///                                             cancel, so the lock screen stays with its
///                                             Unlock key); hold never answers
@MainActor
final class DebugAuthenticator: LockAuthenticator {
    let device: LockAvailability
    let result: String

    init(device: LockAvailability, result: String) {
        self.device = device
        self.result = result
    }

    /// From the launch arguments, or nil when none of them is given (the real device).
    static func fromLaunchOptions() -> DebugAuthenticator? {
        let defaults = UserDefaults.standard
        let device = defaults.string(forKey: "debugLockDevice")
        let result = defaults.string(forKey: "debugLockResult")
        guard device != nil || result != nil || defaults.bool(forKey: "debugLock") else { return nil }
        let availability: LockAvailability
        switch device?.lowercased() {
        case "touchid": availability = .available(.touchID)
        case "opticid": availability = .available(.opticID)
        case "passcode": availability = .available(.passcode)
        case "nopasscode": availability = .noPasscode
        default: availability = .available(.faceID)
        }
        return DebugAuthenticator(device: availability, result: result ?? "cancel")
    }

    static var forcesLock: Bool { UserDefaults.standard.bool(forKey: "debugLock") }

    func availability() -> LockAvailability { device }

    func authenticate(reason: String) async -> LockAuthResult {
        if result == "hold" {
            try? await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
            return .cancelled
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        if device == .noPasscode { return .noPasscode }
        switch result {
        case "success": return .success
        case "lockout": return .lockout
        default: return .cancelled
        }
    }
}
#endif

extension AppLock {
    /// The app's lock.
    static let shared = AppLock.live()

    /// The device's authenticator, saved settings.
    static func live() -> AppLock {
        let settings = UserDefaultsSettings()
        #if DEBUG
        if let debug = DebugAuthenticator.fromLaunchOptions() {
            return AppLock(settings: settings, authenticator: debug,
                           enabledOverride: DebugAuthenticator.forcesLock ? true : nil)
        }
        #endif
        return AppLock(settings: settings, authenticator: DeviceAuthenticator())
    }
}
