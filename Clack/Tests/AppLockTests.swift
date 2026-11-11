import Combine
import LocalAuthentication
import XCTest
@testable import Clack

// App lock: the state machine with an injected clock and authenticator. No Face ID, no
// UIKit: the tests send the lifecycle events AppLockPresenter forwards from UIKit, in
// the orders iOS sends them (including the system sheet's own inactive/active bounce).

@MainActor
final class FakeAuthenticator: LockAuthenticator {
    var device: LockAvailability = .available(.faceID)
    /// Answers given at once, in order (success when empty), unless `holds`.
    var results: [LockAuthResult] = []
    /// Keep each request waiting until `answer(_:)`, as the system sheet does.
    var holds = false
    var reasons: [String] = []
    private var waiting: CheckedContinuation<LockAuthResult, Never>?

    var isWaiting: Bool { waiting != nil }

    func availability() -> LockAvailability { device }

    func authenticate(reason: String) async -> LockAuthResult {
        reasons.append(reason)
        if holds { return await withCheckedContinuation { waiting = $0 } }
        return results.isEmpty ? .success : results.removeFirst()
    }

    func answer(_ result: LockAuthResult) {
        let waiting = waiting
        self.waiting = nil
        waiting?.resume(returning: result)
    }
}

final class FakeSettings: SettingsBackend {
    var values: [String: Any] = [:]
    func savedValue(forKey key: String) -> Any? { values[key] }
    func save(_ value: Any, forKey key: String) { values[key] = value }
}

final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

@MainActor
final class AppLockTests: XCTestCase {
    private var settings: FakeSettings!
    private var auth: FakeAuthenticator!
    private var clock: FakeClock!
    private var covers: [Bool] = []
    private var cancellables: Set<AnyCancellable> = []

    override func setUp() async throws {
        settings = FakeSettings()
        auth = FakeAuthenticator()
        clock = FakeClock()
        covers = []
        cancellables = []
    }

    private func makeLock(enabled: Bool, grace: LockGrace? = nil) -> AppLock {
        settings.values[AppSettings.appLockKey] = enabled
        if let grace { settings.values[AppSettings.appLockGraceKey] = grace.rawValue }
        let clock = clock!
        let lock = AppLock(settings: settings, authenticator: auth, now: { clock.now })
        // Every change of the cover, to check there's no flicker.
        lock.$isCovered.dropFirst().sink { [weak self] in self?.covers.append($0) }.store(in: &cancellables)
        return lock
    }

    /// Lets the unlock task the lock started run (it is on the main actor too).
    private func settle(until condition: () -> Bool = { false }) async {
        for _ in 0..<50 {
            if condition() { return }
            await Task.yield()
        }
    }

    /// Launch to the foreground with an unlocked lock (as after a successful unlock).
    private func unlockedLock(grace: LockGrace = .oneMinute) async -> AppLock {
        let lock = makeLock(enabled: true, grace: grace)
        lock.didBecomeActive()
        await settle { !lock.isLocked }
        XCTAssertFalse(lock.isLocked)
        covers = []
        auth.reasons.removeAll()
        return lock
    }

    private func leave(_ lock: AppLock, for seconds: TimeInterval) {
        lock.willDeactivate()
        lock.didEnterBackground()
        clock.advance(seconds)
        lock.willEnterForeground()
    }

    // MARK: Off

    func testOffByDefaultNeverCoversOrAsks() async {
        let lock = AppLock(settings: settings, authenticator: auth)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isCovered)
        lock.didBecomeActive()
        leave(lock, for: 3600)
        lock.didBecomeActive()
        await settle()
        XCTAssertFalse(lock.isCovered)
        XCTAssertTrue(auth.reasons.isEmpty)
        XCTAssertEqual(AppSettings.appLockGrace(in: settings), .oneMinute)
    }

    // MARK: Cold launch

    func testColdLaunchStartsLockedAndAsksOnceActive() async {
        let lock = makeLock(enabled: true)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isCovered, "covered from the first frame")
        XCTAssertTrue(auth.reasons.isEmpty, "nothing is asked before the app is active")
        lock.didBecomeActive()
        await settle { !lock.isLocked }
        XCTAssertEqual(auth.reasons, ["Unlock Clack"])
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isCovered)
        XCTAssertTrue(lock.isInView)
    }

    // MARK: Grace

    func testInactiveOnlyCoversAndNeverLocks() async {
        let lock = await unlockedLock()
        lock.willDeactivate()           // app switcher, Control Center
        XCTAssertTrue(lock.isCovered, "the app switcher's snapshot shows the lock screen")
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isInView)
        clock.advance(3600)
        lock.didBecomeActive()
        await settle()
        XCTAssertFalse(lock.isCovered)
        XCTAssertTrue(auth.reasons.isEmpty)
        XCTAssertEqual(covers, [true, false])
    }

    func testBackWithinTheGracePeriodStaysOpen() async {
        let lock = await unlockedLock(grace: .oneMinute)
        leave(lock, for: 59)
        XCTAssertFalse(lock.isLocked)
        XCTAssertTrue(lock.isCovered, "still covered until active")
        lock.didBecomeActive()
        await settle()
        XCTAssertFalse(lock.isCovered)
        XCTAssertTrue(auth.reasons.isEmpty)
    }

    func testAwayForTheGracePeriodLocksAndAsks() async {
        let lock = await unlockedLock(grace: .oneMinute)
        leave(lock, for: 60)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(auth.reasons.isEmpty, "asked only once active")
        lock.didBecomeActive()
        await settle { !lock.isLocked }
        XCTAssertEqual(auth.reasons.count, 1)
        XCTAssertFalse(lock.isCovered)
        XCTAssertEqual(covers, [true, false], "covered once, uncovered once: no flicker")
    }

    func testEachGracePeriod() async {
        for (grace, under, over) in [(LockGrace.fiveMinutes, 299.0, 300.0), (.fifteenMinutes, 899, 900)] {
            let lock = await unlockedLock(grace: grace)
            leave(lock, for: under)
            XCTAssertFalse(lock.isLocked, "\(grace)")
            lock.didBecomeActive()
            leave(lock, for: over)
            XCTAssertTrue(lock.isLocked, "\(grace)")
        }
    }

    func testImmediatelyLocksOnAnyReturnFromTheBackground() async {
        let lock = await unlockedLock(grace: .immediately)
        leave(lock, for: 0.5)
        XCTAssertTrue(lock.isLocked)
        // ...but going inactive alone still doesn't.
        let other = await unlockedLock(grace: .immediately)
        other.willDeactivate()
        other.didBecomeActive()
        XCTAssertFalse(other.isLocked)
    }

    func testAClockThatWentBackwardsLocks() async {
        let lock = await unlockedLock(grace: .fifteenMinutes)
        lock.willDeactivate()
        lock.didEnterBackground()
        clock.advance(-120)
        lock.willEnterForeground()
        XCTAssertTrue(lock.isLocked)
    }

    func testGraceIsSavedAndInvalidValuesFallBack() {
        let lock = makeLock(enabled: true)
        lock.setGrace(.fifteenMinutes)
        XCTAssertEqual(settings.values[AppSettings.appLockGraceKey] as? Int, 900)
        XCTAssertEqual(AppSettings.appLockGrace(in: settings), .fifteenMinutes)
        settings.values[AppSettings.appLockGraceKey] = 42
        XCTAssertEqual(AppSettings.appLockGrace(in: settings), .oneMinute)
    }

    // MARK: The system sheet's own inactive/active bounce

    func testCancelStaysLockedWithAnUnlockKeyAndNoLoop() async {
        let lock = makeLock(enabled: true)
        auth.holds = true
        lock.didBecomeActive()
        await settle { auth.isWaiting }
        XCTAssertTrue(lock.isAuthenticating)
        lock.willDeactivate()                   // the sheet appears
        auth.answer(.cancelled)
        await settle { !lock.isAuthenticating }
        lock.didBecomeActive()                  // the sheet is gone
        await settle()
        XCTAssertEqual(auth.reasons.count, 1, "a cancelled sheet must not come straight back")
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isCovered)
        XCTAssertNil(lock.problem, "a cancel is not a problem")
        // The Unlock key asks again.
        Task { await lock.unlock() }
        await settle { auth.isWaiting }
        XCTAssertEqual(auth.reasons.count, 2)
        // A second tap while it's asking does nothing.
        await lock.unlock()
        XCTAssertEqual(auth.reasons.count, 2)
        auth.answer(.success)
        await settle { !lock.isLocked }
        XCTAssertFalse(lock.isCovered)
    }

    func testActiveBeforeTheAnswerDoesNotAskTwice() async {
        let lock = makeLock(enabled: true)
        auth.holds = true
        lock.didBecomeActive()
        await settle { auth.isWaiting }
        lock.willDeactivate()
        lock.didBecomeActive()                  // bounce while still asking
        await settle()
        XCTAssertEqual(auth.reasons.count, 1)
        auth.answer(.cancelled)
        await settle { !lock.isAuthenticating }
        XCTAssertEqual(auth.reasons.count, 1)
        XCTAssertTrue(lock.isLocked)
    }

    func testSuccessWhileTheSheetIsStillGoingKeepsTheCoverUntilActive() async {
        let lock = makeLock(enabled: true)
        auth.holds = true
        lock.didBecomeActive()
        await settle { auth.isWaiting }
        lock.willDeactivate()
        auth.answer(.success)
        await settle { !lock.isLocked }
        XCTAssertTrue(lock.isCovered, "the cover stays while the app is inactive")
        lock.didBecomeActive()
        XCTAssertFalse(lock.isCovered)
        XCTAssertEqual(covers, [false], "one change: covered from launch, then uncovered")
        XCTAssertEqual(auth.reasons.count, 1)
    }

    func testLeavingDuringTheSheetAsksAgainOnReturn() async {
        let lock = makeLock(enabled: true)
        auth.holds = true
        lock.didBecomeActive()
        await settle { auth.isWaiting }
        lock.willDeactivate()
        lock.didEnterBackground()
        lock.willEnterForeground()
        lock.didBecomeActive()                  // the system's cancel arrives after this
        auth.answer(.cancelled)
        await settle { auth.reasons.count == 2 }
        XCTAssertEqual(auth.reasons.count, 2, "the return to the app gets its own prompt")
        auth.answer(.success)
        await settle { !lock.isLocked }
        XCTAssertFalse(lock.isCovered)
    }

    func testNotInteractiveAsksAgainWhenActive() async {
        let lock = makeLock(enabled: true)
        auth.holds = true
        lock.didBecomeActive()
        await settle { auth.isWaiting }
        lock.willDeactivate()
        auth.answer(.notInteractive)
        await settle { !lock.isAuthenticating }
        XCTAssertEqual(auth.reasons.count, 1)
        lock.didBecomeActive()
        await settle { auth.reasons.count == 2 }
        XCTAssertEqual(auth.reasons.count, 2)
        auth.answer(.success)
    }

    // MARK: Lockout, no passcode

    func testLockoutStaysLockedAndSaysWhy() async {
        let lock = makeLock(enabled: true)
        auth.results = [.lockout]
        lock.didBecomeActive()
        await settle { lock.problem != nil }
        XCTAssertTrue(lock.isLocked)
        let problem = try? XCTUnwrap(lock.problem)
        XCTAssertTrue(problem?.contains("Face ID") == true)
        XCTAssertTrue(problem?.contains("passcode") == true)
        auth.results = [.success]
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
        XCTAssertNil(lock.problem)
    }

    func testOtherFailuresShowTheirMessage() async {
        let lock = makeLock(enabled: true)
        auth.results = [.failed("Something went wrong.")]
        lock.didBecomeActive()
        await settle { lock.problem != nil }
        XCTAssertEqual(lock.problem, "Something went wrong.")
        XCTAssertTrue(lock.isLocked)
    }

    func testPasscodeRemovedWhileLockedTurnsTheLockOff() async {
        let lock = makeLock(enabled: true)
        auth.results = [.noPasscode]
        lock.didBecomeActive()
        await settle { !lock.isLocked }
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.isCovered)
        XCTAssertEqual(settings.values[AppSettings.appLockKey] as? Bool, false)
    }

    // MARK: The switch

    func testTurningOnNeedsAuthentication() async {
        let lock = makeLock(enabled: false)
        lock.didBecomeActive()
        auth.results = [.cancelled]
        let cancelled = await lock.requestEnabled(true)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertEqual(settings.values[AppSettings.appLockKey] as? Bool, false, "nothing saved")
        auth.results = [.success]
        let changed = await lock.requestEnabled(true)
        XCTAssertEqual(changed, .changed)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertEqual(settings.values[AppSettings.appLockKey] as? Bool, true)
        XCTAssertFalse(lock.isLocked, "never locks on the spot")
        XCTAssertFalse(lock.isCovered)
        XCTAssertEqual(auth.reasons, ["Turn on App Lock", "Turn on App Lock"])
    }

    func testTurningOffNeedsAuthentication() async {
        let lock = await unlockedLock()
        auth.results = [.lockout]
        let failed = await lock.requestEnabled(false)
        guard case .failed = failed else { return XCTFail("\(failed)") }
        XCTAssertTrue(lock.isEnabled)
        auth.results = [.success]
        let changed = await lock.requestEnabled(false)
        XCTAssertEqual(changed, .changed)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertEqual(settings.values[AppSettings.appLockKey] as? Bool, false)
        // Off: leaving and coming back no longer covers or locks.
        leave(lock, for: 3600)
        XCTAssertFalse(lock.isCovered)
    }

    func testTheSwitchsOwnSheetDoesNotFlashTheCover() async {
        let lock = await unlockedLock()
        auth.holds = true
        let task = Task { await lock.requestEnabled(false) }
        await settle { auth.isWaiting }
        lock.willDeactivate()                   // the sheet appears over Settings
        XCTAssertFalse(lock.isCovered, "no lock screen over Settings while it asks")
        auth.answer(.success)
        let outcome = await task.value
        lock.didBecomeActive()
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(covers, [], "never covered")
    }

    func testNoPasscodeDeviceCantTurnItOn() async {
        auth.device = .noPasscode
        let lock = makeLock(enabled: false)
        XCTAssertEqual(lock.availability, .noPasscode)
        let outcome = await lock.requestEnabled(true)
        XCTAssertEqual(outcome, .noPasscode)
        XCTAssertTrue(auth.reasons.isEmpty, "nothing to ask with")
        XCTAssertFalse(lock.isEnabled)
    }

    func testAvailabilityIsCheckedAgainOnReturn() {
        auth.device = .noPasscode
        let lock = makeLock(enabled: false)
        auth.device = .available(.touchID)
        lock.didBecomeActive()
        XCTAssertEqual(lock.availability, .available(.touchID))
        XCTAssertEqual(lock.method.switchTitle, "Require Touch ID")
    }

    // MARK: Per device

    func testTheLockSettingsDoNotSync() {
        for key in [AppSettings.appLockKey, AppSettings.appLockGraceKey,
                    AppSettings.notifyOnBellKey, AppSettings.bellHapticKey, AppSettings.bellFlashKey] {
            XCTAssertNil(SyncedSettings.setting(key), "\(key) must stay on this device")
        }
    }

    func testTheSwitchIsReadFromTheSavedValueOnly() throws {
        // A launch argument lands in the argument domain, which `UserDefaultsSettings`
        // never reads: only the persistent domain.
        let suite = "applock-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = UserDefaultsSettings(defaults: defaults, domain: suite)
        XCTAssertFalse(AppSettings.appLock(in: backend))
        defaults.set(true, forKey: AppSettings.appLockKey)
        XCTAssertTrue(AppSettings.appLock(in: backend))
    }

    // MARK: Words and errors

    func testTheSwitchIsNamedForTheDevice() {
        XCTAssertEqual(LockMethod.faceID.switchTitle, "Require Face ID")
        XCTAssertEqual(LockMethod.touchID.switchTitle, "Require Touch ID")
        XCTAssertEqual(LockMethod.opticID.switchTitle, "Require Optic ID")
        XCTAssertEqual(LockMethod.passcode.switchTitle, "Require passcode")
        XCTAssertEqual(LockGrace.allCases.map(\.rawValue), [0, 60, 300, 900])
        XCTAssertEqual(LockGrace.standard, .oneMinute)
    }

    func testLocalAuthenticationErrorsMap() {
        XCTAssertEqual(DeviceAuthenticator.result(for: .userCancel, message: ""), .cancelled)
        XCTAssertEqual(DeviceAuthenticator.result(for: .systemCancel, message: ""), .cancelled)
        XCTAssertEqual(DeviceAuthenticator.result(for: .appCancel, message: ""), .cancelled)
        XCTAssertEqual(DeviceAuthenticator.result(for: .userFallback, message: ""), .cancelled)
        XCTAssertEqual(DeviceAuthenticator.result(for: .biometryLockout, message: ""), .lockout)
        XCTAssertEqual(DeviceAuthenticator.result(for: .passcodeNotSet, message: ""), .noPasscode)
        XCTAssertEqual(DeviceAuthenticator.result(for: .notInteractive, message: ""), .notInteractive)
        XCTAssertEqual(DeviceAuthenticator.result(for: .authenticationFailed, message: "No."), .failed("No."))
    }
}
