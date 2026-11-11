import SwiftUI
import UIKit

/// Settings > Bell: a notification when a session rings out of sight (asks iOS for
/// permission only when switched on), and the haptic and flash for the session on screen.
struct BellSettingsSection: View {
    @Environment(\.palette) private var p
    @AppStorage(AppSettings.notifyOnBellKey) private var notify = false
    @AppStorage(AppSettings.bellHapticKey) private var haptic = true
    @AppStorage(AppSettings.bellFlashKey) private var flash = false
    @State private var permission: NotificationPermission?
    @State private var asking = false
    /// Switched on, and iOS said no.
    @State private var refused = false
    var centre: BellNotificationCentre = SessionBell.shared.centre

    static let id = "settings.bell"

    var body: some View {
        PanelSection("Bell") {
            VStack(spacing: 0) {
                SettingToggleRow(
                    title: "Notify on bell",
                    detail: "A notification when a session rings the terminal bell while you're not looking at it.",
                    isOn: Binding(get: { notify }, set: { flipNotify($0) }))
                    .disabled(asking)
                CardDivider()
                SettingToggleRow(title: "Haptic", detail: "A tap when the session on screen rings the bell.", isOn: $haptic)
                CardDivider()
                SettingToggleRow(title: "Flash", detail: "The terminal flashes when the session on screen rings the bell.", isOn: $flash)
            }
            .cardBackground()
            if permission == .denied, notify || refused {
                deniedNote
            }
            SectionNote("Notifications only come while Clack is still running: iOS pauses it soon after you switch away (mosh sessions pause at once), so a bell after that goes unheard.")
            tip
        }
        .task {
            await refreshPermission()
            #if DEBUG
            // -debugBellPermission denied: show the note as after switching it on.
            if UserDefaults.standard.string(forKey: "debugBellPermission") == "denied" { refused = true }
            // -debugBellNotify YES: switch "Notify on bell" on ~1 s in, as a tap does (the
            // system's permission question, the first time).
            if UserDefaults.standard.bool(forKey: "debugBellNotify"), !notify {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                flipNotify(true)
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Back from iOS Settings: notifications may have been allowed there.
            Task { await refreshPermission() }
        }
    }

    private func refreshPermission() async {
        permission = await centre.permission()
    }

    private func flipNotify(_ on: Bool) {
        guard on else {
            notify = false
            refused = false
            return
        }
        asking = true
        Task {
            let allowed = await BellPermission.enable(using: centre)
            asking = false
            notify = allowed
            refused = !allowed
            await refreshPermission()
        }
    }

    private var deniedNote: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionNote("Notifications are off for Clack in iOS Settings, so none can show.", symbol: "bell.slash")
            Button {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("Open iOS Settings", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        }
    }

    /// "Tell me when it's done": the shell rings the bell after the command.
    private var tip: some View {
        (Text("Tip: end a long command with ")
            + Text(verbatim: "; printf '\\a'").font(Typeface.mono(13, .medium, relativeTo: .footnote)).foregroundColor(p.text.color)
            + Text(" to hear when it's done."))
            .font(.footnote)
            .foregroundStyle(p.textSecondary.color)
            .fixedSize(horizontal: false, vertical: true)
    }
}
