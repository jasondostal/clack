import Foundation
import UIKit
#if DEBUG
import notify
#endif

/// Tells the resume coordinator what UIKit says about the app's lifecycle. The coordinator
/// itself knows nothing of UIKit (its tests drive it directly).
@MainActor
final class ResumeLifecycle {
    private static var installed: ResumeLifecycle?

    /// Starts listening (once per process).
    static func install(_ coordinator: ResumeCoordinator) {
        guard installed == nil else { return }
        installed = ResumeLifecycle(coordinator: coordinator)
    }

    private let coordinator: ResumeCoordinator
    private var observers: [NSObjectProtocol] = []

    private init(coordinator: ResumeCoordinator) {
        self.coordinator = coordinator
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didEnterBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.enteringForeground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.terminating() }
        })
        #if DEBUG
        installDebugHooks()
        #endif
    }

    /// Suspends at once (see ResumeCoordinator.swift for why), inside a background task so
    /// iOS doesn't freeze the process half-way through the Keychain and file writes.
    private func didEnterBackground() {
        let app = UIApplication.shared
        let task = BackgroundTask()
        task.id = app.beginBackgroundTask(withName: "Suspend mosh sessions") {
            MainActor.assumeIsolated { task.end(app) }
        }
        Task {
            await coordinator.enteredBackground()
            task.end(app)
        }
    }

    @MainActor
    private final class BackgroundTask {
        var id = UIBackgroundTaskIdentifier.invalid
        func end(_ app: UIApplication) {
            guard id != .invalid else { return }
            app.endBackgroundTask(id)
            id = .invalid
        }
    }

    // MARK: Debug hooks

    #if DEBUG
    private var tokens: [Int32] = []

    /// Exercising resume without waiting for iOS: see LaunchOptions.
    private func installDebugHooks() {
        let coordinator = self.coordinator
        observe("dev.ducktyping.clack.debug.suspend") { await coordinator.enteredBackground() }
        observe("dev.ducktyping.clack.debug.resume") { coordinator.enteringForeground() }
        observe("dev.ducktyping.clack.debug.suspend-exit") { await Self.suspendAndExit(coordinator) }
        if let after = LaunchOptions.suspendExitAfter {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                await Self.suspendAndExit(coordinator)
            }
        }
    }

    private static func suspendAndExit(_ coordinator: ResumeCoordinator) async {
        await coordinator.enteredBackground()
        NSLog("Clack: debug: sessions suspended, exiting")
        exit(0)
    }

    private func observe(_ name: String, _ action: @escaping @MainActor () async -> Void) {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, DispatchQueue.main) { _ in
            MainActor.assumeIsolated {
                NSLog("Clack: debug: %@", name)
                Task { await action() }
            }
        }
        if status == NOTIFY_STATUS_OK { tokens.append(token) }
    }
    #endif
}
