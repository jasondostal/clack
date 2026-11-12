import ClackTransport
import SwiftUI

// What agent forwarding looks like: the Allow card and the toasts over a session, the
// glyph on a forwarding session's row in the Sessions menu, and the host editor's row.

/// The key-with-waves glyph for "this session forwards your keys".
struct AgentGlyph: View {
    static let symbol = "key.radiowaves.forward.fill"
    @Environment(\.palette) private var p

    var body: some View {
        Image(systemName: Self.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(p.accent.color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(p.raised.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
                .strokeBorder(p.accent.color.opacity(0.5), lineWidth: 1))
            .fixedSize()
            .accessibilityLabel("Forwarding your keys")
    }
}

// MARK: - Over the session

/// The Allow card and the use toasts, over the top of the terminal. Neither covers the
/// screen nor takes the keyboard: the terminal stays usable underneath.
struct AgentSessionOverlay: View {
    @ObservedObject var agent: AgentSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            // Below the session bar: in the top inset on a Dynamic Island phone in
            // portrait, a row of its own otherwise.
            let top = geometry.safeAreaInsets.top >= 44 ? Space.s : 52
            VStack(spacing: Space.s) {
                if let prompt = agent.prompt {
                    AgentPromptCard(prompt: prompt) { agent.answer($0) }
                        .id(prompt.id)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
                if let toast = agent.toast {
                    AgentToastView(toast: toast)
                        .id(toast.id)
                        .transition(.opacity)
                }
            }
            .padding(.top, top)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .animation(Motion.animation(reduceMotion: reduceMotion), value: agent.prompt?.id)
        .animation(Motion.animation(reduceMotion: reduceMotion), value: agent.toast?.id)
    }
}

/// "box wants to sign with laptop key": Deny, Allow, and Allow for this session.
struct AgentPromptCard: View {
    let prompt: AgentPrompt
    let answer: (AgentAnswer) -> Void
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: AgentGlyph.symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(p.accent.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(prompt.title)
                        .font(.headline)
                        .foregroundStyle(p.text.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($titleFocused)
                    Text(prompt.detail)
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            AdaptiveStack(spacing: Space.s) {
                Button { answer(.deny) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                Button { answer(.allow) } label: { Text("Allow").frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
            }
            Button { answer(.allowForSession) } label: {
                Text("Allow for this session")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(PressDimStyle())
            .foregroundStyle(p.accent.color)
            .accessibilityHint("Allows \(prompt.keyName) without asking until this session ends")
        }
        .padding(Space.l)
        .frame(maxWidth: 440)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
            .strokeBorder(p.accent.color.opacity(0.6), lineWidth: 1.5))
        .padding(.horizontal, Space.gutter)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { answer(.deny) }
        .onAppear {
            titleFocused = true
            Haptics.warning()
        }
    }
}

/// "Signed with laptop key", for a moment.
struct AgentToastView: View {
    let toast: AgentToast
    @Environment(\.palette) private var p

    var body: some View {
        Label(toast.text, systemImage: toast.isWarning ? "exclamationmark.circle" : AgentGlyph.symbol)
            .font(Typeface.mono(12, .medium, relativeTo: .caption))
            .foregroundStyle(toast.isWarning ? p.stalled.color : p.text.color)
            .lineLimit(2)
            .padding(.horizontal, Space.m)
            .padding(.vertical, 6)
            .background(Capsule().fill(p.surface.color))
            .overlay(Capsule().strokeBorder((toast.isWarning ? p.stalled.color : p.accent.color).opacity(0.45), lineWidth: 1))
            .padding(.horizontal, Space.gutter)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.updatesFrequently)
            .onAppear { UIAccessibility.post(notification: .announcement, argument: toast.text) }
    }
}

// MARK: - Host editor

/// The editor's words for agent forwarding (tested: they carry the security warning).
enum AgentEditorText {
    static let title = "Forward agent"
    static let warning = "Only for servers you trust: anyone with root there can use your keys while you're connected."
    static let notOverMosh = "Agent forwarding needs an SSH session: it doesn't run while this host connects with mosh."
    static let noKey = "This host signs in with a password, so no key is offered until you choose one."
    static let faceID = "A Secure Enclave key set to ask each time asks for Face ID before every signature instead."

    /// The note under the row, if any: mosh first (nothing runs), then a password host
    /// with nothing to offer.
    static func note(carrier: Carrier, setting: AgentForwarding, signInKey: UUID?) -> String? {
        if carrier == .mosh { return notOverMosh }
        if setting.isEnabled && setting.offeredKeyIDs(signInKey: signInKey).isEmpty { return noKey }
        return nil
    }
}

/// "Forward agent": the host editor's row. Off by default; when on, how each use is
/// confirmed and which keys are offered (the sign-in key, plus any picked here).
struct AgentForwardingSection: View {
    @Binding var setting: AgentForwarding
    let carrier: Carrier
    /// The key the host signs in with (nil: password).
    let signInKeyID: UUID?
    let keys: [StoredKeyInfo]
    @State private var picking = false
    @Environment(\.palette) private var p

    private var offered: [UUID] { setting.offeredKeyIDs(signInKey: signInKeyID) }

    private func name(_ id: UUID) -> String { keys.first { $0.id == id }?.name ?? "Key missing on this iPhone" }

    private var asksEachTime: Bool {
        offered.contains { id in keys.first { $0.id == id }?.kind.requiresUserPresence == true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Agent forwarding")
            VStack(alignment: .leading, spacing: Space.s) {
                Toggle(isOn: $setting.isEnabled) {
                    Label(AgentEditorText.title, systemImage: AgentGlyph.symbol)
                        .font(.body.weight(.medium))
                        .foregroundStyle(p.text.color)
                }
                .tint(p.accent.color)
                .disabled(carrier == .mosh && !setting.isEnabled)
                Text(AgentEditorText.warning)
                    .font(.footnote)
                    .foregroundStyle(setting.isEnabled ? p.stalled.color : p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
            .cardBackground()
            if setting.isEnabled {
                ChoiceTiles(options: [
                    .init(value: AgentForwarding.Confirmation.ask, title: "Ask each time",
                          detail: "Allow or deny every signature.", symbol: "hand.raised"),
                    .init(value: AgentForwarding.Confirmation.allowWhileConnected, title: "Allow while connected",
                          detail: "Signs without asking. Each use is still shown.", symbol: "checkmark.shield"),
                ], selection: $setting.confirmation)
                keysCard
            }
            if let note = AgentEditorText.note(carrier: carrier, setting: setting, signInKey: signInKeyID) {
                SectionNote(note, symbol: carrier == .mosh ? "exclamationmark.circle" : "key.slash")
            } else if setting.isEnabled && asksEachTime {
                SectionNote(AgentEditorText.faceID, symbol: "faceid")
            }
        }
        .sheet(isPresented: $picking) {
            AgentKeyPicker(setting: $setting, signInKeyID: signInKeyID, keys: keys)
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        #if DEBUG
        .task {
            guard AgentLaunchOptions.openKeyPicker, setting.isEnabled else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            picking = true
        }
        #endif
    }

    private var keysCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Keys offered")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(p.textSecondary.color)
            VStack(spacing: 0) {
                if offered.isEmpty {
                    Text("None yet")
                        .font(.body)
                        .foregroundStyle(p.textTertiary.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.l)
                        .padding(.vertical, Space.m)
                }
                ForEach(Array(offered.enumerated()), id: \.element) { index, id in
                    if index > 0 { CardDivider() }
                    HStack(spacing: Space.m) {
                        Image(systemName: "key.horizontal")
                            .foregroundStyle(p.textSecondary.color)
                        Text(name(id))
                            .font(Typeface.mono(15, relativeTo: .body))
                            .foregroundStyle(p.text.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Space.s)
                        if id == signInKeyID { CarrierBadge(label: "signs in") }
                    }
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.m)
                    .accessibilityElement(children: .combine)
                }
            }
            .cardBackground()
            Button { picking = true } label: {
                Label("Choose keys", systemImage: "checklist").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
            .accessibilityHint("Picks more keys to offer to this host")
        }
    }
}

/// Which keys a host's agent offers: the sign-in key always (it's how the host signs in
/// anyway), any others ticked here. Nothing is ticked by default.
struct AgentKeyPicker: View {
    @Binding var setting: AgentForwarding
    let signInKeyID: UUID?
    let keys: [StoredKeyInfo]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    var body: some View {
        PanelScaffold(title: "Keys offered", closeLabel: "Done", close: { dismiss() }) {
            EmptyView()
        } content: {
            PanelSection("Offer to this host") {
                if keys.isEmpty {
                    EmptyCard(symbol: "key.horizontal", title: "No keys yet",
                              message: "Make or import a key in Keys first.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                            if index > 0 { CardDivider() }
                            row(key)
                        }
                    }
                    .cardBackground()
                }
                SectionNote("Only ticked keys are listed to the server. The key this host signs in with is always offered.",
                            symbol: "info.circle")
            }
        }
    }

    private func row(_ key: StoredKeyInfo) -> some View {
        let isSignIn = key.id == signInKeyID
        let on = isSignIn || setting.extraKeyIDs.contains(key.id)
        return Button {
            guard !isSignIn else { return }
            Haptics.key()
            if let index = setting.extraKeyIDs.firstIndex(of: key.id) {
                setting.extraKeyIDs.remove(at: index)
            } else {
                setting.extraKeyIDs.append(key.id)
            }
        } label: {
            HStack(spacing: Space.m) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(on ? p.accent.color : p.stroke.color)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(key.name)
                        .font(Typeface.mono(15, .medium, relativeTo: .body))
                        .foregroundStyle(p.text.color)
                        .lineLimit(1)
                    Text(isSignIn ? "Signs in to this host" : key.kind.badge ?? key.keyType ?? "Key")
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .disabled(isSignIn)
        .accessibilityLabel(key.name + (isSignIn ? ", signs in to this host" : ""))
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}
