import ClackTransport
import SwiftUI

/// Add or edit one port forward of a host (inside the host editor; saved with the host).
/// X closes, Save keeps the rule; problems show under their field once left or on Save.
struct ForwardRuleEditorView: View {
    /// nil = a new rule.
    let original: PortForward?
    /// The host's other rules (their local ports are taken).
    let others: [PortForward]
    let save: (PortForward) -> Void
    var delete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = ForwardRuleInput.Draft()
    @State private var loaded = false
    @State private var visited: Set<ForwardRuleInput.Field> = []
    @State private var triedSave = false
    @FocusState private var focus: ForwardRuleInput.Field?

    private var problems: [ForwardRuleInput.Field: String] { ForwardRuleInput.problems(draft, others: others) }

    private func shown(_ field: ForwardRuleInput.Field) -> String? {
        guard triedSave || visited.contains(field) else { return nil }
        return problems[field]
    }

    var body: some View {
        PanelScaffold(title: original == nil ? "New forward" : "Edit forward", closeLabel: "Cancel", close: { dismiss() }) {
            Button("Save", action: attemptSave)
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .padding(.trailing, Space.s)
        } content: {
            PanelSection("Kind") {
                ChoiceTiles(options: [
                    .init(value: PortForward.Kind.local, title: "Port",
                          detail: "A port on this device reaches one host and port from the server (ssh -L).",
                          symbol: "arrow.right.circle"),
                    .init(value: PortForward.Kind.dynamic, title: "SOCKS proxy",
                          detail: "Apps that speak SOCKS5 reach anything the server can (ssh -D).",
                          symbol: "point.3.filled.connected.trianglepath.dotted"),
                ], selection: $draft.kind)
            }
            PanelSection("On this device") {
                PanelField(label: "Local port", text: $draft.localPort, placeholder: draft.kind == .local ? "8080" : "1080",
                           mono: true, keyboard: .numberPad, field: .localPort, focus: $focus,
                           problem: shown(.localPort),
                           hint: ForwardRuleInput.localPortNote(draft) ?? "Listens on 127.0.0.1 (localhost) only.") { advance() }
            }
            if draft.kind == .local {
                PanelSection("From the server, reach") {
                    VStack(alignment: .leading, spacing: Space.s) {
                        HStack(alignment: .top, spacing: Space.m) {
                            PanelField(label: "Host", text: $draft.destinationHost, placeholder: "localhost", mono: true,
                                       keyboard: .URL, field: .destinationHost, focus: $focus,
                                       problem: shown(.destinationHost), showsMessages: false) { advance() }
                            PanelField(label: "Port", text: $draft.destinationPort, placeholder: "80", mono: true,
                                       keyboard: .numberPad, field: .destinationPort, focus: $focus,
                                       problem: shown(.destinationPort), showsMessages: false) { advance() }
                                .frame(width: 104)
                        }
                        ForEach([ForwardRuleInput.Field.destinationHost, .destinationPort], id: \.self) { field in
                            if let problem = shown(field) { FieldProblem(text: problem) }
                        }
                        SectionNote("As the server resolves it: localhost is the server itself.")
                    }
                }
            }
            PanelSection("Label") {
                PanelField(label: "Label", text: $draft.label, placeholder: "Optional, e.g. grafana", field: .label,
                           focus: $focus, problem: shown(.label), hint: "Shown in the forwards list.", submit: .done) {
                    focus = nil
                }
            }
            SectionNote(ForwardsWording.foregroundOnly, symbol: "iphone")
            if let delete {
                Button(role: .destructive) {
                    delete()
                    dismiss()
                } label: {
                    Label("Delete forward", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .destructive, compact: true))
            }
        }
        .onChange(of: focus) { old, _ in if let old { visited.insert(old) } }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let original { draft = ForwardRuleInput.Draft(original) }
        }
    }

    private func advance() {
        let order: [ForwardRuleInput.Field] = draft.kind == .local ? [.localPort, .destinationHost, .destinationPort, .label]
                                                                   : [.localPort, .label]
        guard let focus, let index = order.firstIndex(of: focus), index + 1 < order.count else {
            self.focus = nil
            return
        }
        self.focus = order[index + 1]
    }

    private func attemptSave() {
        guard let rule = ForwardRuleInput.rule(from: draft, id: original?.id ?? UUID(), others: others) else {
            withAnimation(Motion.animation(reduceMotion: reduceMotion)) { triedSave = true }
            Haptics.warning()
            focus = ForwardRuleInput.Field.allCases.first { problems[$0] != nil }
            return
        }
        save(rule)
        dismiss()
    }
}
