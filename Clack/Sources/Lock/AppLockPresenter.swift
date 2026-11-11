import Combine
import SwiftUI
import UIKit

/// Puts the lock screen over everything: its own window above the app's (so it covers
/// full-screen sessions, sheets and panels too), shown synchronously when the app goes
/// inactive so the app switcher's snapshot is the lock screen.
///
/// Input: while locked, whatever had the keyboard (the terminal) resigns, so nothing can
/// be typed into a session; it gets the keyboard back on unlock if it is still on screen.
/// Sessions are not touched: a mosh session that resumes on return (ResumeCoordinator,
/// which listens to the same notifications on its own) reconnects under the lock screen.
@MainActor
final class AppLockPresenter {
    private static var installed: AppLockPresenter?

    /// Starts once per process. Call as early as the first view appears.
    static func install(_ lock: AppLock, theme: ThemeStore) {
        guard installed == nil else { return }
        let presenter = AppLockPresenter(lock: lock, theme: theme)
        installed = presenter
        presenter.start()
    }

    private let lock: AppLock
    private let theme: ThemeStore
    private var window: UIWindow?
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    /// What had the keyboard before the lock took it away.
    private weak var keyboardOwner: UIResponder?
    private weak var previousKeyWindow: UIWindow?

    private init(lock: AppLock, theme: ThemeStore) {
        self.lock = lock
        self.theme = theme
    }

    private func start() {
        observe(UIApplication.willResignActiveNotification) { $0.lock.willDeactivate() }
        observe(UIApplication.didEnterBackgroundNotification) { presenter in
            presenter.lock.didEnterBackground()
            // The keyboard isn't part of the cover; take it down for the snapshot.
            if presenter.lock.isEnabled { presenter.takeKeyboard() }
        }
        observe(UIApplication.willEnterForegroundNotification) { $0.lock.willEnterForeground() }
        observe(UIApplication.didBecomeActiveNotification) { $0.lock.didBecomeActive() }
        // A keyboard coming up while locked goes down again. (A session opened at launch
        // under the lock makes its terminal first responder in the app's window, which
        // isn't key while the lock window is: no keyboard shows and no keys reach it;
        // checked in the simulator. The keyboard comes back with the app's window.)
        observe(UIResponder.keyboardWillShowNotification) { presenter in
            if presenter.lock.isLocked { presenter.takeKeyboard() }
        }
        // @Published sends before the property changes: use the value it sends.
        lock.$isCovered.removeDuplicates().sink { [weak self] covered in
            self?.setCovered(covered)
        }.store(in: &cancellables)
        lock.$isLocked.removeDuplicates().sink { [weak self] locked in
            guard locked, let self else { return }
            self.takeKeyboard()
            self.makeLockWindowKey()
        }.store(in: &cancellables)
        // Installed after the app became active (it normally is installed before).
        if UIApplication.shared.applicationState == .active { lock.didBecomeActive() }
    }

    private func observe(_ name: Notification.Name, _ action: @escaping @MainActor (AppLockPresenter) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
            }
        })
    }

    // MARK: Window

    private var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    private func setCovered(_ covered: Bool) {
        if covered {
            show()
        } else {
            hide()
        }
    }

    private func show() {
        guard let scene else { return }
        if window == nil || window?.windowScene !== scene {
            let window = UIWindow(windowScene: scene)
            // Above the app's windows and the keyboard's, so a keyboard on its way down
            // (or one a session asks for while locked) is never drawn over it.
            window.windowLevel = UIWindow.Level(rawValue: 10_000_100)
            let host = UIHostingController(rootView: LockRoot(lock: lock, theme: theme))
            host.view.backgroundColor = theme.palette.canvas.uiColor
            host.view.accessibilityViewIsModal = true
            window.rootViewController = host
            self.window = window
        }
        guard let window else { return }
        window.layer.removeAllAnimations()
        window.alpha = 1
        window.isHidden = false
        // Drawn now, before UIKit takes the app switcher's snapshot.
        window.layoutIfNeeded()
        if lock.isLocked { makeLockWindowKey() }
    }

    private func hide() {
        guard let window, !window.isHidden else { return }
        let finish = { [weak self] in
            guard let self, let window = self.window, !self.lock.isCovered else { return }
            window.isHidden = true
            window.alpha = 1
            self.previousKeyWindow?.makeKey()
            self.previousKeyWindow = nil
            self.giveKeyboardBack()
        }
        if Motion.reduceMotion {
            finish()
        } else {
            UIView.animate(withDuration: Motion.state, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                window.alpha = 0
            } completion: { _ in
                MainActor.assumeIsolated { finish() }
            }
        }
    }

    private func makeLockWindowKey() {
        guard let window, !window.isHidden, !window.isKeyWindow else { return }
        if let key = window.windowScene?.windows.first(where: { $0.isKeyWindow && $0 !== window }) {
            previousKeyWindow = key
        }
        window.makeKey()
    }

    // MARK: Keyboard

    private func takeKeyboard() {
        // Searched in the app's own windows: with the lock window key, the responder
        // chain (sendAction to nil) wouldn't reach a terminal in another window.
        guard let responder = firstResponder() else { return }
        keyboardOwner = responder
        _ = responder.resignFirstResponder()
        if lock.isLocked { makeLockWindowKey() }
    }

    private func firstResponder() -> UIView? {
        let windows = scene?.windows ?? []
        for window in windows where window !== self.window {
            if let found = Self.firstResponder(in: window) { return found }
        }
        return nil
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) { return found }
        }
        return nil
    }

    private func giveKeyboardBack() {
        defer { keyboardOwner = nil }
        guard let owner = keyboardOwner as? UIView, owner.window != nil, !owner.isFirstResponder else { return }
        _ = owner.becomeFirstResponder()
    }
}

private struct LockRoot: View {
    @ObservedObject var lock: AppLock
    @ObservedObject var theme: ThemeStore

    var body: some View {
        LockScreen(lock: lock)
            .environment(\.palette, theme.palette)
            .preferredColorScheme(.dark)
            .tint(theme.palette.accent.color)
    }
}

/// Hooks the lock into the root view: installs the window once the first view appears,
/// and draws the lock screen in the root view too while covered, for the frames before
/// the window is up (a cold launch).
struct AppLockHost: ViewModifier {
    let lock: AppLock
    let theme: ThemeStore

    func body(content: Content) -> some View {
        content
            .overlay {
                LockCoverStandIn(lock: lock)
            }
            .onAppear { AppLockPresenter.install(lock, theme: theme) }
    }
}

private struct LockCoverStandIn: View {
    @ObservedObject var lock: AppLock

    var body: some View {
        if lock.isCovered {
            LockScreen(lock: lock, interactive: false)
                .accessibilityHidden(true)
        }
    }
}
