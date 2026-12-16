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
        HostConnector.hostLookup = { [weak hosts] id in hosts?.host(id: id) }  // jump hosts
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
                .environmentObject(SessionManager.shared)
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
    /// Every open session; the one on screen is shown over the hosts list.
    @EnvironmentObject private var sessions: SessionManager
    @State private var panel: HostListView.Panel?
    @State private var saveOffer: HostProfile?
    @State private var didApplyLaunchOptions = false
    @State private var showsFullNotice = false

    var body: some View {
        HostListView(openSession: open, panel: $panel, saveOffer: $saveOffer)
            .accessibilityHidden(sessions.visibleID != nil)
            .fullScreenCover(isPresented: Binding(get: { sessions.visibleID != nil },
                                                  set: { if !$0 { sessions.leave() } })) {
                SessionDeckView(manager: sessions)
            }
            .alert("Too many sessions", isPresented: $showsFullNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(SessionManager.fullMessage)
            }
            .task { await applyLaunchOptions() }
            // An ssh:// link: Quick connect, filled in; connecting is still a tap away.
            .onOpenURL { url in
                guard let prefill = QuickConnectAddress.prefill(from: url) else { return }
                sessions.leave()
                panel = .quickConnect(prefill: prefill)
            }
            // Bells: which session is in front (one behind it notifies), and a tapped bell
            // notification brings its session forward (SessionBell, SessionOpenRequest).
            .onChange(of: sessions.visibleID, initial: true) { _, _ in
                SessionOpenRequest.frontSessionID = sessions.visible.map { SessionOpenRequest.id(for: $0.session) }
            }
            .onReceive(NotificationCenter.default.publisher(for: SessionOpenRequest.openRequested)) { note in
                guard let id = note.userInfo?[SessionOpenRequest.sessionIDKey] as? UUID,
                      let controller = sessions.sessions.first(where: { SessionOpenRequest.id(for: $0.session) == id })
                else { return }
                panel = nil
                sessions.show(controller.id)
            }
    }

    /// Opens a session (or returns to the host's open one).
    private func open(_ target: SessionTarget) {
        if sessions.open(target) == .full { showsFullNotice = true }
    }

    private func installSessionHooks() {
        let activity = self.activity
        let saved = self.hosts
        // A tab can outlive its saved login. Neither reconnecting nor
        // switching tabs should update a deleted or repurposed profile.
        func savedID(_ target: SessionTarget) -> UUID? {
            guard let login = target.login, login.isSaved,
                  let host = saved.host(id: login.host.id),
                  target.canReturn(to: .host(host.openingWith(login.host.carrier))) else { return nil }
            return host.id
        }
        sessions.onRunning = { controller in
            guard let id = savedID(controller.target) else { return }
            activity.markConnected(id, rexPane: controller.isOnScreen ? controller.session.rexPane : nil)
        }
        sessions.onShowRexPane = { controller, pane in
            guard let id = savedID(controller.target) else { return }
            activity.markViewed(pane, on: id)
        }
        // A quick-connect session that worked, left or ended: offer to save the host.
        sessions.onLeft = { controller in
            if case .quick(let host) = controller.target, hosts.host(id: host.id) == nil { saveOffer = host }
        }
    }

    private func applyLaunchOptions() async {
        guard !didApplyLaunchOptions else { return }
        didApplyLaunchOptions = true
        installSessionHooks()
        ResumeLifecycle.install(resume)
        SessionBackgroundGrace.install(sessions)
        // The mosh sessions iOS ended the app under come back as they were, in order,
        // the one on screen on screen (ResumeCoordinator, SessionManager).
        let reopen: (records: [SuspendedSession], show: UUID?) =
            LaunchOptions.noAutoResume ? ([], nil) : resume.sessionsToReopenAtLaunch()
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
        if !reopen.records.isEmpty {
            sessions.restore(reopen.records, showing: reopen.show)
        } else if LaunchOptions.demo {
            open(.demo)
        } else if let name = LaunchOptions.openHost {
            if let host = hosts.host(matching: name) {
                open(.host(host))
            } else {
                NSLog("Clack: -open %@: no saved host by that name or hostname", name)
            }
        }
        #if DEBUG
        openDebugSessions()
        #endif
    }

    #if DEBUG
    /// -debugOpenSessions, -debugShowSession (SessionLaunchOptions.swift).
    private func openDebugSessions() {
        let names = LaunchOptions.openSessions
        guard !names.isEmpty else { return }
        let typed = LaunchOptions.typeSessions
        var opened: [(name: String, id: UUID)] = []
        for (index, name) in names.enumerated() {
            guard let host = hosts.host(matching: name) else {
                NSLog("Clack: -debugOpenSessions %@: no saved host by that name", name)
                continue
            }
            let input = typed.flatMap { index < $0.count ? $0[index] : nil } ?? LaunchOptions.typeOnStart
            let make = sessions.makeController
            sessions.makeController = { target, title in
                SessionController(target: target, title: title, resume: resume, initialInput: input)
            }
            if case .opened(let id) = sessions.open(.host(host), newSession: true, show: false) {
                opened.append((name, id))
            }
            sessions.makeController = make
        }
        let show = LaunchOptions.showSession
        if show == "hosts" { return }
        if let target = opened.first(where: { $0.name == show }) ?? opened.last {
            sessions.show(target.id)
        }
    }
    #endif
}
