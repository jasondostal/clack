import SwiftUI

/// One unsent edit. It never goes to snippet storage, the pasteboard or sync.
struct TerminalComposition: Identifiable {
    let id = UUID()
    var text = ""
    var recovered = false
}

extension PasteGuard {
    /// The same warning applies to a paste and to a local edit. A multiline
    /// edit can run immediately in a shell without bracketed paste.
    static func confirmation(_ text: String, bracketed: Bool, edit: (() -> Void)? = nil,
                             confirm: @escaping () -> Void) -> ConfirmationRequest {
        let count = lines(text).count
        return ConfirmationRequest(
            title: count == 1 ? "Paste one line with Return?" : "Paste \(count) lines?",
            message: bracketed
                ? "The program asked for bracketed paste. Most shells hold the text until you press Return."
                : "Each line can run as a command the moment it arrives. Check it first.",
            detailCaption: summary(text), detail: preview(text), detailLineLimit: 1,
            confirmTitle: "Paste", confirmSymbol: "doc.on.clipboard", edit: edit, confirm: confirm)
    }

    static func removingFinalReturns(_ text: String) -> String {
        var result = text[...]
        while result.last?.isNewline == true { result.removeLast() }
        return String(result)
    }
}

struct TerminalComposer: View {
    let draft: TerminalComposition
    let title: String
    @ObservedObject var session: TerminalSession
    let controls: TerminalControls
    let retry: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @Environment(\.verticalSizeClass) private var vertical
    @State private var text: String
    @State private var focused = false
    @State private var confirmation: ConfirmationRequest?

    init(draft: TerminalComposition, title: String, session: TerminalSession, controls: TerminalControls,
         retry: ((String) -> Void)?) {
        self.draft = draft
        self.title = title
        self.session = session
        self.controls = controls
        self.retry = retry
        _text = State(initialValue: draft.text)
    }

    private var needsReview: Bool { PasteGuard.needsConfirmation(text) }
    private var canInsert: Bool { !text.isEmpty && session.state == .running }
    private var edited: Bool { !text.isEmpty && (draft.recovered || text != draft.text) }

    var body: some View {
        VStack(alignment: .leading, spacing: vertical == .compact ? Space.xs : Space.m) {
            PanelHeader(title: "Compose", closeLabel: "Close composer", close: close) {
                if vertical == .compact, focused, text.last?.isNewline == true {
                    Button("Trim ↵") { text = PasteGuard.removingFinalReturns(text) }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                        .accessibilityLabel("Remove trailing Return")
                }
                Button(needsReview ? "Review" : "Insert", action: submit)
                    .buttonStyle(KeycapButtonStyle(compact: true))
                    .disabled(!canInsert)
                    .accessibilityHint(needsReview ? "Review line breaks before pasting" : "Inserts without pressing Return")
            }
            if vertical != .compact {
                Label(title, systemImage: "terminal")
                    .font(Typeface.mono(14, .medium, relativeTo: .subheadline))
                    .lineLimit(1).truncationMode(.middle)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .padding(.horizontal, Space.gutter)
            }
            editor.padding(.horizontal, Space.gutter)
            if vertical != .compact || !focused || session.state != .running {
                footer
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .padding(.horizontal, Space.gutter)
                    .padding(.bottom, vertical == .compact ? 0 : Space.s)
            }
        }
        .foregroundStyle(p.text.color)
        .canvasBackground()
        .interactiveDismissDisabled(edited)
        .accessibilityAction(.escape, close)
        .confirmationPanel($confirmation)
        .onAppear { focused = true }
        .onChange(of: confirmation?.id) { _, id in focused = id == nil }
        .onChange(of: session.state) { _, state in
            if state != .running { confirmation = nil }
        }
    }

    private var editor: some View {
        CommandTextView(text: $text, isFocused: $focused, palette: p)
            .accessibilityLabel("Command or prompt")
            .accessibilityIdentifier("composer-input")
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Write a command or prompt")
                        .font(Typeface.mono(15, relativeTo: .body))
                        .foregroundStyle(p.textTertiary.color)
                        .padding(.leading, 5).padding(.top, Space.s)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, Space.s)
            .frame(minHeight: 64, maxHeight: .infinity)
            .background(p.surface.color, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control)
                .strokeBorder(focused ? p.accent.color : p.stroke.color))
    }

    @ViewBuilder private var footer: some View {
        if session.state != .running {
            if let retry, !text.isEmpty, case .ended = session.state {
                VStack(alignment: .leading, spacing: Space.xs) {
                    if vertical != .compact || !focused {
                        Text(draft.recovered ? "This pane is unavailable. Copy your draft or try again."
                                             : "Session disconnected. Your draft hasn’t been sent.")
                            .font(.footnote).foregroundStyle(p.textSecondary.color)
                    }
                    Button {
                        retry(text)
                        dismiss()
                    } label: {
                        Label("Reconnect with draft", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    .accessibilityHint("Reopens this editor only for the same pane. Nothing is sent.")
                }
            } else {
                FieldProblem(text: "Session unavailable. You can still select and copy this draft.")
            }
        } else if text.last?.isNewline == true {
            Button {
                text = PasteGuard.removingFinalReturns(text)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Remove trailing Return", systemImage: "delete.left")
                    Label("Trim Return", systemImage: "delete.left")
                    Text("Trim ↵")
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(p.accent.color).frame(minHeight: 44)
            }
            .accessibilityLabel("Remove trailing Return")
        } else {
            Text(needsReview ? "Line breaks can run commands. Review before pasting."
                             : "Insert types the text without pressing Return.")
                .font(.footnote).foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func close() {
        guard edited else { dismiss(); return }
        focused = false
        confirmation = ConfirmationRequest(
            title: "Discard this draft?", message: "Nothing has been sent to the terminal.",
            confirmTitle: "Discard", destructive: true, cancelTitle: "Keep editing",
            confirm: { dismiss() })
    }

    private func submit() {
        guard canInsert else { return }
        let input = text
        if needsReview {
            focused = false
            confirmation = PasteGuard.confirmation(input, bracketed: controls.bracketedPaste) {
                insert(input)
            }
        } else {
            insert(input)
        }
    }

    private func insert(_ input: String) {
        guard session.state == .running, controls.view != nil else { return }
        controls.sendPaste(input)
        // After an insert, the natural next step is to finish the line.
        controls.keyboardLent = true
        dismiss()
    }
}
