import SwiftUI
import UIKit
#if DEBUG
import notify
#endif

/// The session screen over the hosts list: whichever open session is on screen. Switching
/// slides the next one in from the side it is on; its terminal (kept by its controller)
/// is moved into place, so nothing is redrawn from scratch and nothing is reconnected.
struct SessionDeckView: View {
    @ObservedObject var manager: SessionManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p

    private var slide: AnyTransition {
        if reduceMotion { return .opacity }
        let forward = manager.switchedForward
        return .asymmetric(insertion: .move(edge: forward ? .trailing : .leading),
                           removal: .move(edge: forward ? .leading : .trailing))
    }

    var body: some View {
        ZStack {
            p.terminal.background.color.ignoresSafeArea()
            if let controller = manager.visible {
                SessionView(controller: controller, manager: manager)
                    .id(controller.id)
                    .transition(slide)
            }
        }
        .animation(Motion.animation(reduceMotion: reduceMotion), value: manager.visibleID)
    }
}

/// Gives open SSH sessions the short background grace iOS allows a background task, and
/// closes them cleanly when it runs out (iOS is about to suspend the app; an SSH
/// connection can't survive that). Mosh sessions are suspended separately, at once, by
/// `ResumeLifecycle`. Coming back before the grace runs out, nothing has changed.
/// No audio, location or VoIP background modes: only `beginBackgroundTask`.
@MainActor
final class SessionBackgroundGrace {
    private static var installed: SessionBackgroundGrace?

    static func install(_ manager: SessionManager) {
        guard installed == nil else { return }
        installed = SessionBackgroundGrace(manager: manager)
    }

    private let manager: SessionManager
    private var task = UIBackgroundTaskIdentifier.invalid
    private var observers: [NSObjectProtocol] = []

    private init(manager: SessionManager) {
        self.manager = manager
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didEnterBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.endTask() }
        })
        #if DEBUG
        installDebugHooks()
        #endif
    }

    private func didEnterBackground() {
        guard manager.needsBackgroundGrace, task == .invalid else { return }
        let app = UIApplication.shared
        task = app.beginBackgroundTask(withName: "Keep SSH sessions open briefly") { [weak self] in
            MainActor.assumeIsolated { self?.expired() }
        }
        // No time granted at all: they would die with the suspension anyway.
        if task == .invalid { manager.backgroundGraceEnded() }
    }

    private func expired() {
        manager.backgroundGraceEnded()
        endTask()
    }

    private func endTask() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    // MARK: Debug hooks

    #if DEBUG
    private var tokens: [Int32] = []

    /// Switching and the background grace without taps: see SessionLaunchOptions.swift.
    private func installDebugHooks() {
        let manager = self.manager
        observe("dev.ducktyping.clack.debug.grace-expired") { manager.backgroundGraceEnded() }
        observe("dev.ducktyping.clack.debug.session-next") { manager.showNeighbour(forward: true) }
        observe("dev.ducktyping.clack.debug.session-previous") { manager.showNeighbour(forward: false) }
        observe("dev.ducktyping.clack.debug.session-leave") { manager.leave() }
        observe("dev.ducktyping.clack.debug.session-return") {
            if let id = manager.lastVisibleID ?? manager.sessions.last?.id { manager.show(id) }
        }
        if let after = LaunchOptions.graceExpireAfter {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                manager.backgroundGraceEnded()
            }
        }
    }

    private func observe(_ name: String, _ action: @escaping @MainActor () -> Void) {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, DispatchQueue.main) { _ in
            MainActor.assumeIsolated {
                NSLog("Clack: debug: %@", name)
                action()
            }
        }
        if status == NOTIFY_STATUS_OK { tokens.append(token) }
    }
    #endif
}
