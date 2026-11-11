import Foundation

// App lock: Clack's screens behind Face ID / Touch ID / the passcode.
//
// What it is: a guard on the app's UI for a phone that is already unlocked (handed to
// someone, left on a desk). It is not what protects keys: those are in the Keychain or
// the Secure Enclave either way. Sessions keep running underneath; nothing disconnects.
//
// When it locks: on a cold launch, and on coming back from the background once the app
// was away for at least the grace period. Merely going inactive (the app switcher, Control
// Center, a notification pulled down, the system's own Face ID sheet) never locks; it
// only covers the screen, so the app switcher's snapshot shows the lock screen and not a
// terminal. The cover goes as soon as the app is active again.
//
// The system authentication sheet makes the app inactive and then active again. So an
// unlock is asked for by itself once per return to the foreground (the first `.active`
// after locking), never on every `.active`: a cancelled sheet leaves the lock screen
// with its Unlock key, not a loop of sheets. While Clack itself is asking (unlocking, or
// the Settings switch), going inactive doesn't put up the cover either, so turning the
// switch off doesn't flash the lock screen over Settings.
//
// The setting is per device (it isn't in `SyncedSettings`): each device has its own
// biometry and its own idea of who holds it.

/// What the device unlocks with: the switch says "Require Face ID" and so on.
enum LockMethod: Equatable {
    case faceID, touchID, opticID, passcode

    var name: String {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        case .passcode: return "passcode"
        }
    }

    var switchTitle: String { "Require " + name }

    var symbol: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .passcode: return "lock.fill"
        }
    }
}

/// Whether the lock can be used on this device.
enum LockAvailability: Equatable {
    case available(LockMethod)
    /// No device passcode: there is nothing to unlock with (and the phone itself is open).
    case noPasscode
    case unavailable(String)
}

/// How one authentication went.
enum LockAuthResult: Equatable {
    case success
    /// The user (or the system, or the app going to the background) cancelled.
    case cancelled
    /// Biometry is locked out after failed attempts.
    case lockout
    /// The device has no passcode (any more).
    case noPasscode
    /// Asked while the app wasn't active: nothing was shown; ask again when it is.
    case notInteractive
    case failed(String)
}

/// Face ID / Touch ID / passcode, behind a protocol so tests and screenshots can stand in.
@MainActor
protocol LockAuthenticator: AnyObject {
    func availability() -> LockAvailability
    /// Biometry with the passcode as fallback (`deviceOwnerAuthentication`).
    func authenticate(reason: String) async -> LockAuthResult
}

/// How long Clack may be in the background before it locks.
enum LockGrace: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    static let standard = LockGrace.oneMinute

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var title: String {
        switch self {
        case .immediately: return "Immediately"
        case .oneMinute: return "1 min"
        case .fiveMinutes: return "5 min"
        case .fifteenMinutes: return "15 min"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .immediately: return "Immediately"
        case .oneMinute: return "After 1 minute"
        case .fiveMinutes: return "After 5 minutes"
        case .fifteenMinutes: return "After 15 minutes"
        }
    }
}

@MainActor
final class AppLock: ObservableObject {
    /// The app's lifecycle as the lock sees it.
    enum Phase: Equatable { case active, inactive, background }

    /// What turning the switch on or off came to.
    enum SwitchOutcome: Equatable {
        case changed
        /// Cancelled at the system sheet: the switch stays as it was.
        case cancelled
        /// No device passcode: it can't be turned on.
        case noPasscode
        case failed(String)
    }

    /// Locked: the lock screen is up until an authentication succeeds.
    @Published private(set) var isLocked: Bool
    /// The lock screen is up (locked, or the privacy cover while the app is inactive or
    /// in the background).
    @Published private(set) var isCovered: Bool
    @Published private(set) var isAuthenticating = false
    /// Why the last unlock didn't work (shown on the lock screen); nil after a cancel.
    @Published private(set) var problem: String?
    @Published private(set) var isEnabled: Bool
    @Published private(set) var grace: LockGrace
    /// What the device can unlock with, as of the last check (launch, each return to
    /// the app, Settings appearing).
    @Published private(set) var availability: LockAvailability

    private(set) var phase: Phase = .inactive
    private let settings: SettingsBackend
    let authenticator: LockAuthenticator
    private let now: () -> Date
    /// The cover shown while inactive or in the background (not locked).
    private var privacyCover = false
    /// When the app went to the background unlocked (nil: not away, or already locked).
    private var backgroundedAt: Date?
    /// Ask for an unlock by itself at the next `.active` (once per return).
    private var promptWhenActive: Bool
    /// Clack's own authentications in flight: the inactive/active bounce they cause is not
    /// the user leaving.
    private var asking = 0

    /// `enabledOverride`: debug screenshots turn the lock on for one run without saving it.
    init(settings: SettingsBackend, authenticator: LockAuthenticator, now: @escaping () -> Date = Date.init,
         enabledOverride: Bool? = nil) {
        self.settings = settings
        self.authenticator = authenticator
        self.now = now
        let enabled = enabledOverride ?? AppSettings.appLock(in: settings)
        isEnabled = enabled
        grace = AppSettings.appLockGrace(in: settings)
        availability = authenticator.availability()
        // A cold launch starts locked.
        isLocked = enabled
        isCovered = enabled
        promptWhenActive = enabled
    }

    /// The method to name in Settings and on the Unlock key.
    var method: LockMethod {
        if case .available(let method) = availability { return method }
        return .passcode
    }

    /// Checks again what the device can unlock with (a passcode or Face ID may have been
    /// set up or removed in iOS Settings meanwhile).
    func refreshAvailability() {
        let current = authenticator.availability()
        if current != availability { availability = current }
    }

    /// The app is on screen and not covered: the user can see what's in it.
    var isInView: Bool { phase == .active && !isCovered }

    // MARK: Lifecycle (AppLockPresenter forwards UIKit's notifications)

    /// willResignActive: the app switcher, Control Center, a system sheet.
    func willDeactivate() {
        if phase == .active { phase = .inactive }
        if isEnabled, asking == 0 { privacyCover = true }
        update()
    }

    func didEnterBackground() {
        phase = .background
        if isEnabled {
            privacyCover = true
            if !isLocked, backgroundedAt == nil { backgroundedAt = now() }
        }
        update()
    }

    func willEnterForeground() {
        phase = .inactive
        if isEnabled, !isLocked, let since = backgroundedAt {
            let away = now().timeIntervalSince(since)
            // A clock that went backwards is not a reason to stay open.
            if away < 0 || away >= grace.seconds { lockNow() }
        }
        backgroundedAt = nil
        if isLocked { promptWhenActive = true }
        update()
    }

    func didBecomeActive() {
        phase = .active
        if !isLocked { privacyCover = false }
        update()
        refreshAvailability()
        promptIfDue()
    }

    /// Asks for an unlock by itself if this return to the foreground hasn't yet.
    private func promptIfDue() {
        guard isLocked, promptWhenActive, asking == 0, phase == .active else { return }
        promptWhenActive = false
        Task { await self.authenticateToUnlock() }
    }

    // MARK: Unlocking

    /// The Unlock key.
    func unlock() async {
        guard isLocked, asking == 0 else { return }
        await authenticateToUnlock()
    }

    private func authenticateToUnlock() async {
        guard isLocked else { return }
        asking += 1
        isAuthenticating = true
        problem = nil
        let result = await authenticator.authenticate(reason: "Unlock Clack")
        asking -= 1
        isAuthenticating = false
        guard isLocked else { return }
        switch result {
        case .success:
            isLocked = false
            // Still inactive while the system sheet goes away: keep the cover until active.
            privacyCover = isEnabled && phase != .active
        case .cancelled:
            problem = nil
        case .lockout:
            problem = "\(method == .passcode ? "Unlocking" : method.name) is locked after too many tries. Unlock again to use your passcode."
        case .noPasscode:
            // The device passcode was removed (which takes the passcode): nothing can
            // unlock the app any more, and the phone itself is open. Turn the lock off.
            setEnabled(false)
            isLocked = false
            privacyCover = false
        case .notInteractive:
            // Nothing was shown: ask once the app is active (if it says so while active,
            // leave it to the Unlock key rather than asking in a loop).
            if phase != .active { promptWhenActive = true }
        case .failed(let message):
            problem = message
        }
        update()
        // The app left and came back while this was in flight (the system cancelled it):
        // that return gets its own prompt. A cancel at the sheet itself doesn't re-arm it.
        promptIfDue()
    }

    private func lockNow() {
        isLocked = true
        problem = nil
    }

    private func update() {
        let covered = isLocked || privacyCover
        if covered != isCovered { isCovered = covered }
    }

    // MARK: Settings

    /// Turning the lock on or off needs a successful authentication first.
    func requestEnabled(_ on: Bool) async -> SwitchOutcome {
        guard on != isEnabled else { return .changed }
        refreshAvailability()
        if on, availability == .noPasscode { return .noPasscode }
        asking += 1
        let result = await authenticator.authenticate(reason: on ? "Turn on App Lock" : "Turn off App Lock")
        asking -= 1
        switch result {
        case .success:
            setEnabled(on)
            return .changed
        case .noPasscode:
            if on { return .noPasscode }
            // Nothing to protect with: off is the only state that works.
            setEnabled(false)
            return .changed
        case .cancelled, .notInteractive:
            return .cancelled
        case .lockout:
            return .failed("\(method.name) is locked after too many tries. Try again to use your passcode.")
        case .failed(let message):
            return .failed(message)
        }
    }

    private func setEnabled(_ on: Bool) {
        isEnabled = on
        settings.save(on, forKey: AppSettings.appLockKey)
        // Never lock on the spot: the user just proved who they are.
        isLocked = false
        privacyCover = false
        backgroundedAt = nil
        promptWhenActive = false
        problem = nil
        update()
    }

    func setGrace(_ grace: LockGrace) {
        self.grace = grace
        settings.save(grace.rawValue, forKey: AppSettings.appLockGraceKey)
    }
}
