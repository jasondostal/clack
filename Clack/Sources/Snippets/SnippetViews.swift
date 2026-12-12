import SwiftUI

/// What the snippet editor opens on.
enum SnippetEditTarget: Identifiable {
    case new
    case edit(Snippet)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let snippet): return snippet.id.uuidString
        }
    }

    var original: Snippet? {
        if case .edit(let snippet) = self { return snippet }
        return nil
    }
}

// MARK: - List

/// Snippets, outside a session (Hosts > More > Snippets): add, edit, delete (asks
/// first), reorder. A panel in the app's style: X closes, New adds.
struct SnippetListView: View {
    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var editing: SnippetEditTarget?
    @State private var confirmation: ConfirmationRequest?
    @State private var reordering = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Snippets", close: { dismiss() }) {
                if reordering {
                    Button("Done") { withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { reordering = false } }
                        .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                        .padding(.trailing, Space.s)
                        .accessibilityHint("Stops reordering")
                } else {
                    Button { editing = .new } label: { Label("New", systemImage: "plus") }
                        .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                        .padding(.trailing, Space.s)
                        .accessibilityLabel("New snippet")
                }
            }
            if snippets.snippets.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xxl) {
                        EmptyCard(symbol: SnippetsKey.symbol, title: "No snippets yet",
                                  message: "Save commands you type often with New, then send one into any session with two taps: the snippets key in the session bar.")
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.m)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }
            } else {
                list
            }
        }
        .canvasBackground()
        .sheet(item: $editing) { target in
            SnippetEditorView(original: target.original)
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        .confirmationPanel($confirmation)
        .alert("Couldn't save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .onChange(of: snippets.snippets.count) { _, count in if count < 2 { reordering = false } }
        #if DEBUG
        .task {
            if let name = LaunchOptions.snippetEditor {
                if LaunchOptions.isFlag(name) {
                    editing = .new
                } else if let snippet = snippets.snippet(named: name) {
                    editing = .edit(snippet)
                }
            }
            if let name = LaunchOptions.snippetDelete, let snippet = snippets.snippet(named: name) {
                try? await Task.sleep(nanoseconds: 600_000_000)
                confirmDelete(snippet)
            }
            if LaunchOptions.snippetReorder { reordering = true }
        }
        #endif
    }

    private var list: some View {
        List {
            Group {
                if reordering {
                    SectionNote("Drag a snippet by its handle to move it. The session's snippets key lists them in this order.",
                                symbol: "arrow.up.arrow.down")
                        .padding(.horizontal, Space.gutter)
                        .padding(.vertical, Space.s)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            ForEach(snippets.snippets) { snippet in
                SnippetCard(snippet: snippet, reordering: reordering,
                            edit: { editing = .edit(snippet) },
                            delete: { confirmDelete(snippet) })
                    .padding(.horizontal, Space.gutter)
                    .padding(.vertical, Space.xs + 1)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button { confirmDelete(snippet) } label: { Label("Delete", systemImage: "trash") }
                            .tint(p.error.color.opacity(0.85))
                        Button { editing = .edit(snippet) } label: { Label("Edit", systemImage: "pencil") }
                            .tint(p.stroke.color)
                    }
            }
            .onMove { source, destination in
                do { try snippets.move(fromOffsets: source, toOffset: destination) } catch { errorMessage = error.localizedDescription }
            }

            Group {
                if !reordering {
                    VStack(alignment: .leading, spacing: Space.l) {
                        if snippets.snippets.count > 1 {
                            Button {
                                withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { reordering = true }
                            } label: { Label("Reorder", systemImage: "arrow.up.arrow.down") }
                                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                        }
                        SectionNote("Tap a snippet to edit it. In a session, the snippets key in the bar sends one; touch and hold one there to type it without pressing Return.",
                                    symbol: SnippetsKey.symbol)
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.m)
                    .padding(.bottom, Space.xxl)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .environment(\.editMode, .constant(reordering ? .active : .inactive))
    }

    private func confirmDelete(_ snippet: Snippet) {
        confirmation = Self.deleteRequest(snippet) { [snippets] in
            do { try snippets.delete(id: snippet.id) } catch { errorMessage = error.localizedDescription }
        }
    }

    /// The "Delete snippet?" card (the list and the editor).
    static func deleteRequest(_ snippet: Snippet, confirm: @escaping () -> Void) -> ConfirmationRequest {
        ConfirmationRequest(
            title: "Delete \u{201C}\(snippet.title)\u{201D}?",
            message: "It's removed from your other devices too, if they sync with iCloud.",
            detailCaption: "Sends",
            detail: Array(SnippetText.lines(snippet.body).prefix(4)) + (snippet.lineCount > 4 ? ["…"] : []),
            detailLineLimit: 1,
            confirmTitle: "Delete snippet", confirmSymbol: "trash", destructive: true,
            confirm: confirm)
    }
}

/// One snippet on the list: name, the body as it will be sent, and what it does after.
struct SnippetCard: View {
    let snippet: Snippet
    var reordering = false
    let edit: () -> Void
    let delete: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        Button(action: { if !reordering { edit() } }) { content }
            .buttonStyle(CardButtonStyle())
            .disabled(reordering)
            .contextMenu {
                Button(action: edit) { Label("Edit", systemImage: "pencil") }
                Divider()
                Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(snippet.title + ", sends " + snippet.preview + (snippet.pressReturn ? ", then Return" : ""))
            .accessibilityHint("Edits")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Delete", delete)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(snippet.title)
                .font(Typeface.mono(16, .semibold, relativeTo: .body))
                .foregroundStyle(p.text.color)
                .lineLimit(2)
            SnippetBodyPlate(snippet: snippet, lineLimit: 3)
                .padding(.top, Space.s)
            HStack(spacing: Space.m) {
                SnippetReturnLabel(pressReturn: snippet.pressReturn)
                if snippet.lineCount > 1 {
                    Label("\(snippet.lineCount) lines", systemImage: "text.alignleft")
                }
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .foregroundStyle(p.textTertiary.color)
            .labelStyle(TightLabelStyle())
            .padding(.top, Space.s)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The body in mono on a recessed plate, each line after a `$`, as the host cards show
/// a startup command.
struct SnippetBodyPlate: View {
    let snippet: Snippet
    var lineLimit = 3
    @Environment(\.palette) private var p

    var body: some View {
        let lines = SnippetText.lines(snippet.body)
        let shown = Array(lines.prefix(lineLimit))
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(index == 0 ? "$" : ">").foregroundStyle(p.accent.color)
                    Text(verbatim: line.isEmpty ? " " : line).foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if lines.count > shown.count {
                Text("… \(lines.count - shown.count) more")
                    .foregroundStyle(p.textTertiary.color)
            }
        }
        .font(Typeface.mono(13, relativeTo: .footnote))
        .padding(.horizontal, Space.s)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous).fill(p.canvas.color.opacity(0.6)))
    }
}

/// "Presses Return" / "Types only".
struct SnippetReturnLabel: View {
    let pressReturn: Bool

    var body: some View {
        Label(pressReturn ? "Presses Return" : "Types only, no Return",
              systemImage: pressReturn ? "return" : "text.cursor")
    }
}

// MARK: - Editor

/// Add or edit a snippet: name, the body (mono, several lines), whether Return follows.
/// A panel in the app's style: X closes, Save saves; problems show under their field.
/// `onSaved` gets the saved snippet (the session's picker lists it at once anyway).
struct SnippetEditorView: View {
    let original: Snippet?
    var onSaved: (Snippet) -> Void = { _ in }

    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var name = ""
    @State private var bodyText = ""
    @State private var confirmDiscard = false
    @State private var pressReturn = true
    @State private var loaded = false
    @State private var initial: Snapshot?
    @State private var triedSave = false
    @State private var errorMessage: String?
    @State private var confirmation: ConfirmationRequest?
    @FocusState private var focus: Field?
    /// The body is a UIKit text view (no smart quotes or dashes), focused separately.
    @State private var bodyFocused = false

    enum Field: Hashable { case name }

    private struct Snapshot: Equatable {
        var name: String, body: String, pressReturn: Bool
    }

    private var snapshot: Snapshot { Snapshot(name: name, body: bodyText, pressReturn: pressReturn) }
    private var hasChanges: Bool { initial != nil && initial != snapshot }
    private var bodyBytes: Int { bodyText.utf8.count }
    private var overCap: Bool { bodyBytes > SnippetLimits.maxBodyBytes }

    /// The body's problem: too long shows at once, empty only after Save.
    private var bodyProblem: String? {
        guard let problem = SnippetValidation.bodyProblem(bodyText) else { return nil }
        return overCap || triedSave ? problem : nil
    }

    private var nameProblem: String? { SnippetValidation.nameProblem(name) }

    var body: some View {
        PanelScaffold(title: original == nil ? "New snippet" : "Edit snippet", closeLabel: "Cancel", close: {
            if hasChanges { confirmDiscard = true } else { dismiss() }
        }) {
            Button("Save") { save() }
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .padding(.trailing, Space.s)
        } content: {
            PanelSection("Sends") {
                bodyWell
                HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                    if let bodyProblem {
                        FieldProblem(text: bodyProblem)
                    } else {
                        Text(pressReturn ? "Typed into the session as is, then Return. Several lines go in like a paste."
                                         : "No final Return. Earlier lines may still run when pasted.")
                            .font(.footnote)
                            .foregroundStyle(p.textSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Text("\(SnippetLimits.describe(bytes: bodyBytes)) / 4 KB")
                        .font(Typeface.mono(11, .medium, relativeTo: .caption))
                        .monospacedDigit()
                        .foregroundStyle(overCap ? p.error.color : p.textTertiary.color)
                        .fixedSize()
                        .accessibilityLabel("\(bodyBytes) bytes of 4096")
                }
            }
            PanelField(label: "Name", text: $name,
                       placeholder: SnippetText.lines(bodyText).first ?? "e.g. attach tmux",
                       field: Field.name, focus: $focus, problem: nameProblem,
                       hint: "How it's listed. The first line if empty.",
                       submit: .done) { focus = nil }
            PanelSection("After sending") {
                SettingToggleRow(title: "Press Return",
                                 detail: "Run the command immediately. Turn this off to edit before running. A long press skips Return once.",
                                 isOn: $pressReturn)
                    .cardBackground()
            }
            SectionNote("Snippets sync with iCloud, like your hosts. Don't put passwords or other secrets in them.",
                        symbol: "icloud")
            if let original {
                HStack {
                    Button {
                        focus = nil
                        bodyFocused = false
                        confirmation = SnippetListView.deleteRequest(original) { delete(original) }
                    } label: { Label("Delete snippet", systemImage: "trash") }
                        .buttonStyle(KeycapButtonStyle(kind: .destructive, compact: true))
                    Spacer(minLength: 0)
                }
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .alert("Discard your changes?", isPresented: $confirmDiscard) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .confirmationPanel($confirmation)
        .alert("Couldn't save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .onAppear(perform: load)
    }

    private var bodyWell: some View {
        let problem = bodyProblem != nil
        return ZStack(alignment: .topLeading) {
            CommandTextView(text: $bodyText, isFocused: $bodyFocused, palette: p)
                .frame(minHeight: 120)
                .accessibilityLabel("What the snippet sends")
            if bodyText.isEmpty {
                Text(verbatim: "tmux attach || tmux new")
                    .font(Typeface.mono(15, relativeTo: .body))
                    .foregroundStyle(p.textTertiary.color)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.raised.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(problem ? p.error.color : bodyFocused ? p.accent.color : p.stroke.color,
                          lineWidth: problem || bodyFocused ? 1.5 : 1))
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let original {
            name = original.name
            bodyText = original.body
            pressReturn = original.pressReturn
        }
        initial = snapshot
        #if DEBUG
        if let fill = LaunchOptions.snippetBody { bodyText = fill }
        if LaunchOptions.snippetEditorSave {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { save() }
        }
        #endif
        if original == nil, bodyText.isEmpty {
            // New: straight to typing it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { bodyFocused = true }
        }
    }

    private func save() {
        guard SnippetValidation.bodyProblem(bodyText) == nil, nameProblem == nil else {
            withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { triedSave = true }
            Haptics.warning()
            if nameProblem != nil { focus = .name } else { bodyFocused = true }
            return
        }
        var snippet = original ?? Snippet(name: "", body: "")
        snippet.name = name.trimmingCharacters(in: .whitespaces)
        snippet.body = bodyText
        snippet.pressReturn = pressReturn
        do {
            try snippets.save(snippet)
            onSaved(snippet)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete(_ snippet: Snippet) {
        do {
            try snippets.delete(id: snippet.id)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// A multi-line text view for commands: mono, and none of the typing help that breaks
/// shell text (smart quotes and dashes, autocorrect, capitals). SwiftUI's TextEditor
/// can't turn smart punctuation off.
struct CommandTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let palette: Palette

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: Typeface.monoUI(15))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = palette.text.uiColor
        view.tintColor = palette.accent.uiColor
        view.keyboardAppearance = .dark
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        view.delegate = context.coordinator
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
        view.textColor = palette.text.uiColor
        view.tintColor = palette.accent.uiColor
        if isFocused, !view.isFirstResponder {
            DispatchQueue.main.async { view.becomeFirstResponder() }
        } else if !isFocused, view.isFirstResponder {
            DispatchQueue.main.async { view.resignFirstResponder() }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CommandTextView
        init(_ parent: CommandTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.isFocused = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.isFocused = false }
    }
}
