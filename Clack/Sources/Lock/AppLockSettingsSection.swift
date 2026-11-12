import SwiftUI

/// Settings > App lock: the switch (named for the device's biometry), how long Clack may
/// be away before it locks, and what the lock is and isn't.
struct AppLockSettingsSection: View {
    @ObservedObject var lock: AppLock
    @Environment(\.palette) private var p
    /// The position the switch was moved to while the authentication runs.
    @State private var pending: Bool?
    @State private var problem: String?

    static let id = "settings.lock"

    var body: some View {
        PanelSection("App lock") {
            VStack(spacing: 0) {
                SettingToggleRow(title: lock.method.switchTitle, detail: detail,
                                 isOn: Binding(get: { pending ?? lock.isEnabled }, set: { flip($0) }))
                    .disabled(pending != nil || (!lock.isEnabled && !canTurnOn))
                if lock.isEnabled {
                    CardDivider()
                    graceRow
                }
            }
            .cardBackground()
            if let problem {
                SectionNote(problem, symbol: "exclamationmark.triangle")
            }
            SectionNote("This guards Clack's screens on an iPhone that's already unlocked. Your keys are protected by the Keychain and the Secure Enclave whether it's on or not.")
        }
        .task { lock.refreshAvailability() }
    }

    private var canTurnOn: Bool {
        if case .available = lock.availability { return true }
        return false
    }

    private var detail: String {
        switch lock.availability {
        case .noPasscode:
            return "Set a passcode for this iPhone in iOS Settings first: Clack unlocks with the iPhone's own Face ID, Touch ID or passcode."
        case .unavailable(let reason):
            return reason
        case .available(.passcode):
            return "Ask for this iPhone's passcode when Clack opens and when you come back to it. Sessions keep running while it's locked."
        case .available(let method):
            return "Ask for \(method.name) when Clack opens and when you come back to it, with the passcode as a fallback. Sessions keep running while it's locked."
        }
    }

    private func flip(_ on: Bool) {
        guard pending == nil, on != lock.isEnabled else { return }
        problem = nil
        pending = on
        Task {
            let outcome = await lock.requestEnabled(on)
            pending = nil
            switch outcome {
            case .changed:
                Haptics.key()
            case .cancelled:
                break
            case .noPasscode:
                problem = "Set a passcode for this iPhone in iOS Settings to use this."
            case .failed(let message):
                problem = message
            }
        }
    }

    private var graceRow: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Lock after").font(.body.weight(.medium)).foregroundStyle(p.text.color)
                Text("How long Clack can be in the background before it asks again.")
                    .font(.footnote).foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GraceChoices(selection: Binding(get: { lock.grace }, set: { lock.setGrace($0) }))
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
    }
}

#if DEBUG
extension SettingsView {
    /// -debugSettingsSection lock|bell: Settings opens scrolled to that section.
    static var debugSection: String? {
        switch UserDefaults.standard.string(forKey: "debugSettingsSection") {
        case "lock": return AppLockSettingsSection.id
        case "bell": return BellSettingsSection.id
        case "remoteCopy": return RemoteCopySettingsSection.id
        default: return nil
        }
    }
}
#endif

/// Four small keys, two by two (a row of four squeezes "Immediately"); the chosen one
/// has an accent outline and accent legend.
private struct GraceChoices: View {
    @Binding var selection: LockGrace
    @Environment(\.palette) private var p

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: Space.s), count: 2)
        LazyVGrid(columns: columns, spacing: Space.s) {
            ForEach(LockGrace.allCases) { option in
                choice(option)
            }
        }
    }

    private func choice(_ option: LockGrace) -> some View {
        let chosen = option == selection
        return Button {
            if !chosen { Haptics.key() }
            selection = option
        } label: {
            Text(option.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(chosen ? p.accent.color : p.text.color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(chosen ? p.raised.color : p.surface.color))
                .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(chosen ? p.accent.color : p.stroke.color, lineWidth: chosen ? 1.5 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel(option.accessibilityTitle)
        .accessibilityAddTraits(chosen ? [.isSelected] : [])
    }
}
