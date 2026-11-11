import ClackTransport
import SwiftUI
import UIKit

@main
struct ClackApp: App {
    @StateObject private var hosts: HostStore
    @StateObject private var activity: HostActivityStore
    @StateObject private var snippets: SnippetStore
    @StateObject private var theme = ThemeStore()
    @StateObject private var sync: CloudSync
    @StateObject private var lock = AppLock.shared

    init() {
        BellNotifications.install()
        #if DEBUG
        if LaunchOptions.freshHosts {
            for file in ["hosts.json", "host-activity.json"] {
                try? FileManager.default.removeItem(at: HostStore.defaultDirectory.appendingPathComponent(file))
            }
        }
        #endif
        let hosts = HostStore()
        let activity = HostActivityStore()
        let snippets = SnippetStore()
        let sync = CloudSync.forApp(hosts: hosts, activity: activity, snippets: snippets)
        _hosts = StateObject(wrappedValue: hosts)
        _activity = StateObject(wrappedValue: activity)
        _snippets = StateObject(wrappedValue: snippets)
        _sync = StateObject(wrappedValue: sync)
    }

    var body: some Scene {
        WindowGroup {
            // Views read the palette from the environment, so a theme change redraws
            // them in place (Settings stays open).
            RootView()
                .environmentObject(hosts)
                .environmentObject(activity)
                .environmentObject(snippets)
                .environmentObject(theme)
                .environmentObject(sync)
                .environmentObject(ResumeCoordinator.shared)
                .environment(\.palette, theme.palette)
                .preferredColorScheme(.dark)
                .tint(theme.palette.accent.color)
                .modifier(AppLockHost(lock: lock, theme: theme))
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var activity: HostActivityStore
    @EnvironmentObject private var resume: ResumeCoordinator
    @EnvironmentObject private var snippets: SnippetStore
    @State private var activeSession: SessionTarget?
    @State private var panel: HostListView.Panel?
    @State private var saveOffer: HostProfile?
    @State private var didApplyLaunchOptions = false

    var body: some View {
        HostListView(openSession: { activeSession = $0 }, panel: $panel, saveOffer: $saveOffer)
            .fullScreenCover(item: $activeSession) { target in
                SessionView(target: target, onRunning: {
                if case .host(let host) = target { activity.markConnected(host.id) }
                if case .resumed(let record) = target, record.isSavedHost { activity.markConnected(record.host.id) }
            }) { didRun in
                    // A quick-connect session that worked: offer to save the host.
                    if case .quick(let host) = target, didRun { saveOffer = host }
                    activeSession = nil
                }
            }
            .task { await applyLaunchOptions() }
    }

    private func applyLaunchOptions() async {
        guard !didApplyLaunchOptions else { return }
        didApplyLaunchOptions = true
        ResumeLifecycle.install(resume)
        // A mosh session iOS ended the app under comes back as it was (ResumeCoordinator).
        let reopen = LaunchOptions.noAutoResume ? nil : resume.sessionToReopenAtLaunch()
        resume.loadStored()
        #if DEBUG
        await DebugSeeding.apply(to: hosts, activity: activity)
        DebugSeeding.seedSnippets(into: snippets)
        if LaunchOptions.landscape,
           let scene = UIApplication.shared.connectedScenes.first(where: { $0 is UIWindowScene }) as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                NSLog("Clack: rotate failed: %@", "\(error)")
            }
        }
        if let editor = LaunchOptions.editor {
            if LaunchOptions.isFlag(editor) {
                panel = .newHost
            } else if let host = hosts.host(matching: editor) {
                panel = .editHost(host)
            }
        } else if let quick = LaunchOptions.quickConnect {
            panel = .quickConnect(prefill: LaunchOptions.isFlag(quick) ? "" : quick)
        } else if LaunchOptions.knownHosts || LaunchOptions.forgetHost != nil {
            panel = .knownHosts
        } else if LaunchOptions.keys || LaunchOptions.keyImport != nil || LaunchOptions.keyDelete != nil {
            panel = .keys
        } else if LaunchOptions.opensSnippets {
            panel = .snippets
        } else if LaunchOptions.settings {
            panel = .settings
        } else if let files = LaunchOptions.files {
            if LaunchOptions.isFlag(files) {
                panel = .files(.demo)
            } else if let host = hosts.host(matching: files) {
                panel = .files(.host(host))
            }
        }
        if let offer = LaunchOptions.saveOffer, let address = try? QuickConnectAddress.parse(offer) {
            saveOffer = HostProfile(name: address.hostname, hostname: address.hostname, port: address.port,
                                    username: address.username, auth: .password)
        }
        #endif
        if let reopen {
            activeSession = .resumed(reopen)
        } else if LaunchOptions.demo {
            activeSession = .demo
        } else if let name = LaunchOptions.openHost {
            if let host = hosts.host(matching: name) {
                activeSession = .host(host)
            } else {
                NSLog("Clack: -open %@: no saved host by that name or hostname", name)
            }
        }
    }
}
