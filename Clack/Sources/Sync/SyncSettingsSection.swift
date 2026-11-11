import SwiftUI

/// Settings > iCloud: the two sync switches and one line of status, in the panel style.
/// The Keychain switch asks first (its card says exactly what on and off do).
struct SyncSettingsSection: View {
    @EnvironmentObject private var sync: CloudSync
    @Environment(\.palette) private var p
    @Binding var confirmation: ConfirmationRequest?

    static let id = "settings.sync"

    var body: some View {
        PanelSection("iCloud") {
            VStack(spacing: 0) {
                SettingToggleRow(
                    title: "Sync with iCloud",
                    detail: "Hosts, trusted host keys, snippets and these settings, on your devices signed in to the same Apple Account. Off: this iPhone keeps what it has and stops sending or receiving changes.",
                    isOn: Binding(get: { sync.enabled }, set: { sync.setEnabled($0) }))
                CardDivider()
                SettingToggleRow(
                    title: "Sync keys and passwords",
                    detail: sync.keychainSwitching
                        ? (sync.keychainSynced ? "Making copies on this iPhone…" : "Moving them to iCloud Keychain…")
                        : "Private keys and saved passwords, through iCloud Keychain (end-to-end encrypted; iCloud Keychain must be on in iOS Settings). While this is off, a synced host that signs in with a key shows the key as missing on your other devices.",
                    isOn: Binding(get: { sync.keychainSynced }, set: { askToSwitchKeychain($0) }))
                    .disabled(sync.keychainSwitching)
            }
            .cardBackground()
            TimelineView(.periodic(from: .now, by: 30)) { context in
                SectionNote(statusText(now: context.date), symbol: statusSymbol)
            }
            if let error = sync.keychainError {
                SectionNote("Keys and passwords: \(error)", symbol: "exclamationmark.triangle")
            }
        }
        #if DEBUG
        .task {
            // -debugSyncAsk on|off: the Keychain switch's confirmation card.
            guard let ask = LaunchOptions.syncAsk else { return }
            try? await Task.sleep(nanoseconds: 900_000_000)
            askToSwitchKeychain(ask == "on")
        }
        #endif
    }

    private func askToSwitchKeychain(_ on: Bool) {
        guard on != sync.keychainSynced else { return }
        sync.keychainError = nil
        confirmation = on
            ? ConfirmationRequest(
                title: "Sync keys and passwords?",
                message: "Your private keys and saved passwords move into iCloud Keychain, end-to-end encrypted, and appear on your other devices where this is on. Deleting a key or password then deletes it on all of them.",
                confirmTitle: "Sync them", confirmSymbol: "icloud",
                confirm: { Task { await sync.setKeychainSynced(true) } })
            : ConfirmationRequest(
                title: "Stop syncing keys and passwords?",
                message: "This iPhone keeps its own copy of each one, and stops sending or receiving changes. The copies already in iCloud Keychain stay on your other devices: to remove a key everywhere, delete it while this is on.",
                confirmTitle: "Stop syncing", confirmSymbol: "icloud.slash",
                confirm: { Task { await sync.setKeychainSynced(false) } })
    }

    private func statusText(now: Date) -> String {
        switch sync.status {
        case .off:
            return "Sync is off. Hosts and settings stay on this iPhone."
        case .unavailable:
            return "iCloud isn't available, so nothing syncs: sign in to iCloud in iOS Settings, with iCloud Drive on. Clack works the same without it."
        case .synced(let date):
            let ago = LastConnectedText.describe(date, now: now)
            return "Last synced " + (["Just now", "Yesterday"].contains(ago) ? ago.lowercased() : ago) + "."
        case .full(let count):
            return "Clack's iCloud storage is full: \(count == 1 ? "1 item stays" : "\(count) items stay") on this iPhone only. Deleting hosts or snippets you no longer use makes room."
        }
    }

    private var statusSymbol: String {
        switch sync.status {
        case .off, .unavailable: return "icloud.slash"
        case .synced: return "checkmark.icloud"
        case .full: return "exclamationmark.icloud"
        }
    }
}

/// A setting with a title, a line of explanation and a switch (the Settings rows' style).
struct SettingToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    @Environment(\.palette) private var p

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                Text(detail).font(.footnote).foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(p.accent.color)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
    }
}
