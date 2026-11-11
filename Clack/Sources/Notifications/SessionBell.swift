import Foundation
import UIKit
import UserNotifications

// The terminal bell (BEL). On the session you're looking at: a haptic and/or a flash
// (settings). Anywhere else (Clack in the background, or another session in front, or
// the app lock up): a local notification, if that setting is on.
//
// Honest limits: iOS suspends Clack soon after it leaves the screen, and a notification
// can only be posted while it still runs. SSH sessions keep running for those few seconds;
// mosh sessions are suspended the moment the app goes to the background (Resume), so they
// can't ring until they're back, and a bell rung at the server meanwhile is not something
// a resumed session can know about. No background modes, nothing that keeps the app awake.

extension AppSettings {
    /// Bool, default off: a notification when a session rings the bell out of sight. Per
    /// device (notification permission is per device).
    static let notifyOnBellKey = "notifyOnBell"
    /// Bool, default on: a haptic when the session on screen rings the bell.
    static let bellHapticKey = "bellHaptic"
    /// Bool, default off: flash the terminal when the session on screen rings the bell.
    static let bellFlashKey = "bellFlash"

    static func notifyOnBell(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: notifyOnBellKey) == nil ? false : defaults.bool(forKey: notifyOnBellKey)
    }

    static func bellHaptic(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: bellHapticKey) == nil ? true : defaults.bool(forKey: bellHapticKey)
    }

    static func bellFlash(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: bellFlashKey) == nil ? false : defaults.bool(forKey: bellFlashKey)
    }
}

/// One bell notification, as posted.
struct BellNotice: Equatable {
    var identifier: String
    var title: String
    var body: String
    var threadIdentifier: String
    var payload: [String: String]

    static let maxBody = 200

    /// Title: the host. Body: the terminal title the program set, else "Bell". With the
    /// app lock on, never the terminal title: the lock keeps the session out of sight,
    /// and a notification can show on the iPhone's own lock screen.
    static func make(sessionID: UUID, host: String, terminalTitle: String?, private hidesTitle: Bool) -> BellNotice {
        let set = terminalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = hidesTitle || set.isEmpty ? "Bell" : String(set.prefix(maxBody))
        return BellNotice(identifier: "bell." + sessionID.uuidString,
                          title: host,
                          body: body,
                          threadIdentifier: "session." + sessionID.uuidString,
                          payload: SessionOpenRequest.payload(sessionID: sessionID))
    }
}

enum NotificationPermission: Equatable {
    case notDetermined, denied, allowed
}

/// Where notifications go (the system's notification center; tests stand in).
@MainActor
protocol BellNotificationCentre: AnyObject {
    func permission() async -> NotificationPermission
    /// Shows the system's permission question. True if allowed.
    func requestPermission() async -> Bool
    func deliver(_ notice: BellNotice) async
}

@MainActor
final class SessionBell {
    static let shared = SessionBell(centre: BellNotifications.makeCentre())

    /// What a bell came to.
    enum Reaction: Equatable {
        /// The session you're looking at: the feedback the settings ask for (no notification).
        case inView(haptic: Bool, flash: Bool)
        case notified(BellNotice)
        /// Out of sight, but notifications are off in Clack's settings.
        case notifyOff
        /// Out of sight, but one was posted for this session less than 10 s ago.
        case rateLimited
        /// Out of sight, but iOS doesn't let Clack post notifications.
        case notPermitted
    }

    /// At most one notification per session in this many seconds.
    static let minimumInterval: TimeInterval = 10

    let centre: BellNotificationCentre
    private let defaults: UserDefaults
    private let now: () -> Date
    /// The user can see the app (active, not covered by the lock).
    private let appInView: @MainActor () -> Bool
    /// The app lock is on (notifications then leave the terminal title out).
    private let lockOn: @MainActor () -> Bool
    private var lastNotified: [UUID: Date] = [:]

    init(centre: BellNotificationCentre, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         appInView: @escaping @MainActor () -> Bool = { AppLock.shared.isInView },
         lockOn: @escaping @MainActor () -> Bool = { AppLock.shared.isEnabled }) {
        self.centre = centre
        self.defaults = defaults
        self.now = now
        self.appInView = appInView
        self.lockOn = lockOn
    }

    /// The terminal hook: `session` rang the bell. `view` is its terminal (on screen while
    /// in a window, unless `SessionOpenRequest.frontSessionID` says which one is in front).
    func ring(from session: TerminalSession, terminalTitle: String?, view: UIView?) {
        let id = SessionOpenRequest.id(for: session)
        let onScreen = SessionOpenRequest.frontSessionID.map { $0 == id }
            ?? (view.map { $0.window != nil && !$0.isHidden } ?? false)
        let reaction = react(sessionID: id, host: session.title, terminalTitle: terminalTitle, sessionOnScreen: onScreen)
        switch reaction {
        case .inView(let haptic, let flash):
            if haptic { BellFeedback.haptic() }
            if flash, let view { BellFeedback.flash(view) }
        case .notified(let notice):
            Task { await self.post(notice, sessionID: id) }
        case .notifyOff, .rateLimited, .notPermitted:
            break
        }
    }

    /// Decides (and rate-limits) without posting; `.notified` means "post this".
    func react(sessionID: UUID, host: String, terminalTitle: String?, sessionOnScreen: Bool) -> Reaction {
        if sessionOnScreen, appInView() {
            return .inView(haptic: AppSettings.bellHaptic(in: defaults), flash: AppSettings.bellFlash(in: defaults))
        }
        guard AppSettings.notifyOnBell(in: defaults) else { return .notifyOff }
        let now = now()
        if let last = lastNotified[sessionID], now >= last, now.timeIntervalSince(last) < Self.minimumInterval {
            return .rateLimited
        }
        lastNotified[sessionID] = now
        return .notified(BellNotice.make(sessionID: sessionID, host: host, terminalTitle: terminalTitle, private: lockOn()))
    }

    /// Decides and posts (what the terminal hook does, awaited: tests).
    @discardableResult
    func rang(sessionID: UUID, host: String, terminalTitle: String?, sessionOnScreen: Bool) async -> Reaction {
        let reaction = react(sessionID: sessionID, host: host, terminalTitle: terminalTitle, sessionOnScreen: sessionOnScreen)
        guard case .notified(let notice) = reaction else { return reaction }
        return await post(notice, sessionID: sessionID) ? reaction : .notPermitted
    }

    @discardableResult
    private func post(_ notice: BellNotice, sessionID: UUID) async -> Bool {
        guard await centre.permission() == .allowed else {
            // Not a notification: don't hold the next bell back.
            lastNotified[sessionID] = nil
            return false
        }
        await centre.deliver(notice)
        return true
    }
}

/// Turning "Notify on bell" on: asks iOS the first time; false if notifications are off
/// for Clack (Settings then offers the way to iOS Settings).
enum BellPermission {
    @MainActor
    static func enable(using centre: BellNotificationCentre) async -> Bool {
        switch await centre.permission() {
        case .allowed: return true
        case .denied: return false
        case .notDetermined: return await centre.requestPermission()
        }
    }
}

/// The haptic and the flash for a bell on the session on screen.
@MainActor
enum BellFeedback {
    private static let generator = UIImpactFeedbackGenerator(style: .rigid)

    static func haptic() {
        generator.impactOccurred(intensity: 0.9)
    }

    /// A brief wash of the terminal's text colour over the terminal (a visual bell).
    static func flash(_ view: UIView) {
        let flash = CALayer()
        // A scroll view's bounds are its visible part.
        flash.frame = view.bounds
        flash.backgroundColor = Palette.current.terminal.foreground.cgColor
        flash.opacity = 0
        view.layer.addSublayer(flash)
        CATransaction.begin()
        CATransaction.setCompletionBlock { flash.removeFromSuperlayer() }
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = [0.0, 0.22, 0.0]
        animation.keyTimes = [0, 0.25, 1]
        animation.duration = 0.24
        flash.add(animation, forKey: "bell")
        CATransaction.commit()
    }
}

// MARK: - The system's notification center

enum BellNotifications {
    /// Shows bell notifications while Clack is in front too (another session's bell),
    /// and routes a tap to `SessionOpenRequest`. Call at launch, before the app finishes
    /// launching (a tap that launched the app is delivered to it).
    @MainActor
    static func install() {
        UNUserNotificationCenter.current().delegate = BellNotificationDelegate.shared
    }

    @MainActor
    static func makeCentre() -> BellNotificationCentre {
        #if DEBUG
        if let debug = DebugNotificationCentre.fromLaunchOptions() { return debug }
        #endif
        return SystemNotificationCentre()
    }
}

@MainActor
final class SystemNotificationCentre: BellNotificationCentre {
    private var center: UNUserNotificationCenter { .current() }

    func permission() async -> NotificationPermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        default: return .allowed
        }
    }

    func requestPermission() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func deliver(_ notice: BellNotice) async {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.threadIdentifier = notice.threadIdentifier
        content.userInfo = notice.payload
        // The same identifier per session: a later bell replaces the earlier one.
        let request = UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil)
        try? await center.add(request)
    }
}

final class BellNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = BellNotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Only posted when the session isn't the one in view, so show it.
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = SessionOpenRequest.sessionID(in: response.notification.request.content.userInfo)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let id { SessionOpenRequest.requestOpen(sessionID: id) }
            }
        }
        completionHandler()
    }
}

#if DEBUG
/// -debugBellPermission denied|notDetermined|allowed: what Settings is told about
/// notification permission (screenshots of the denied note); posting still goes to the
/// system (which shows it only if it really is allowed).
@MainActor
final class DebugNotificationCentre: BellNotificationCentre {
    private let system = SystemNotificationCentre()
    private let stated: NotificationPermission

    init(stated: NotificationPermission) { self.stated = stated }

    static func fromLaunchOptions() -> DebugNotificationCentre? {
        switch UserDefaults.standard.string(forKey: "debugBellPermission")?.lowercased() {
        case "denied": return DebugNotificationCentre(stated: .denied)
        case "notdetermined": return DebugNotificationCentre(stated: .notDetermined)
        case "allowed": return DebugNotificationCentre(stated: .allowed)
        default: return nil
        }
    }

    func permission() async -> NotificationPermission { stated }
    func requestPermission() async -> Bool { stated == .allowed }
    func deliver(_ notice: BellNotice) async { await system.deliver(notice) }
}
#endif
