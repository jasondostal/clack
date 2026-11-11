import SpliceTransport
import SwiftUI
import UIKit

@main
struct SpliceApp: App {
    @StateObject private var hosts = HostStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(hosts)
                .preferredColorScheme(.dark)
                .tint(Color("AccentColor"))
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var hosts: HostStore
    @State private var activeSession: SessionTarget?
    @State private var didApplyLaunchOptions = false
    #if DEBUG
    private var debugEditor: Bool { LaunchOptions.editor }
    #else
    private var debugEditor: Bool { false }
    #endif

    var body: some View {
        HostListView(openSession: { activeSession = $0 }, startEditing: debugEditor)
            .fullScreenCover(item: $activeSession) { target in
                SessionView(target: target) { activeSession = nil }
            }
            .task { await applyLaunchOptions() }
    }

    private func applyLaunchOptions() async {
        guard !didApplyLaunchOptions else { return }
        didApplyLaunchOptions = true
        #if DEBUG
        await DebugSeeding.apply(to: hosts)
        if LaunchOptions.landscape,
           let scene = UIApplication.shared.connectedScenes.first(where: { $0 is UIWindowScene }) as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                NSLog("Splice: rotate failed: %@", "\(error)")
            }
        }
        #endif
        if LaunchOptions.demo {
            activeSession = .demo
        } else if let name = LaunchOptions.openHost {
            if let host = hosts.host(matching: name) {
                activeSession = .host(host)
            } else {
                NSLog("Splice: -open %@: no saved host by that name or hostname", name)
            }
        }
    }
}
