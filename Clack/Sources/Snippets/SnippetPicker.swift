import SwiftUI
import UIKit

// The session's snippets: one key in the session bar opens a compact panel over the
// terminal; a tap sends a snippet and closes it. TerminalScreen holds a `SnippetPicker`,
// puts `SnippetsKey` in its bar and `.snippetPanel(...)` on its body; everything else
// is here.

extension TerminalControls {
    /// Sends a snippet into the session as if typed: through the terminal view, the
    /// same path as the key row's symbols and the keyboard, so mosh predictions and
    /// SSH see ordinary input. `insertOnly`: never press Return, whatever the snippet says.
    func send(_ snippet: Snippet, insertOnly: Bool = false) {
        guard let view else { return }
        let bytes = SnippetInput.bytes(for: snippet, insertOnly: insertOnly, bracketedPaste: bracketedPaste)
        guard !bytes.isEmpty else { return }
        // A one-shot ctrl is for the next key, not for a whole snippet.
        view.controlLatch.consumed()
        view.send(bytes)
    }
}

/// Whether the panel is open, its search, and the editor or list opened from it.
@MainActor
final class SnippetPicker: ObservableObject {
    @Published private(set) var isOpen = false
    @Published var query = ""
    @Published var editing: SnippetEditTarget?
    @Published var managing = false
    /// The keyboard was up when the panel opened: it comes back when the panel closes.
    private var keyboardWasUp = false
    weak var controls: TerminalControls?

    func open() {
        guard !isOpen else { return }
        let view = controls?.view
        // An open find bar closes first; the keyboard it borrowed counts as the terminal's.
        keyboardWasUp = (view?.isFirstResponder ?? false) || (controls?.closeFindForPanel() ?? false)
        // The panel gets the room the keyboard took; typing goes nowhere meanwhile.
        if keyboardWasUp { _ = view?.resignFirstResponder() }
        query = ""
        isOpen = true
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        query = ""
        guard keyboardWasUp else { return }
        keyboardWasUp = false
        // After the search field (if it had focus) has let go.
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.controls?.view, view.window != nil else { return }
            _ = view.becomeFirstResponder()
        }
    }

    /// Sends it and closes the panel.
    func send(_ snippet: Snippet, insertOnly: Bool = false) {
        Haptics.key()
        KeySound.play()
        controls?.send(snippet, insertOnly: insertOnly)
        close()
    }
}

/// The session bar's snippets key (only while the session is running).
struct SnippetsKey: View {
    static let symbol = "text.line.first.and.arrowtriangle.forward"

    @ObservedObject var picker: SnippetPicker
    var visible: Bool
    var width: CGFloat = 40
    @Environment(\.palette) private var p

    var body: some View {
        if visible {
            Button { picker.isOpen ? picker.close() : picker.open() } label: {
                Image(systemName: Self.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(picker.isOpen ? p.accent.color : p.textSecondary.color)
                    .frame(width: width, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Snippets")
            .accessibilityHint("Lists your snippets to send one")
        }
    }
}

extension View {
    /// The snippets panel over the terminal, and the editor and list it opens.
    func snippetPanel(_ picker: SnippetPicker, controls: TerminalControls, session: TerminalSession) -> some View {
        modifier(SnippetPanelHost(picker: picker, controls: controls, session: session))
    }
}

private struct SnippetPanelHost: ViewModifier {
    @ObservedObject var picker: SnippetPicker
    let controls: TerminalControls
    @ObservedObject var session: TerminalSession
    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { geometry in
                    ZStack(alignment: .bottom) {
                        if picker.isOpen {
                            Color.black.opacity(0.45)
                                .ignoresSafeArea()
                                .onTapGesture { picker.close() }
                                .accessibilityHidden(true)
                                .transition(.opacity)
                            SnippetPickerPanel(picker: picker,
                                               listHeight: min(360, max(130, geometry.size.height - 230)))
                                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                .animation(Motion.animation(reduceMotion: reduceMotion), value: picker.isOpen)
            }
            .sheet(item: $picker.editing) { target in
                SnippetEditorView(original: target.original)
                    .environment(\.palette, p)
                    .presentationBackground(p.canvas.color)
            }
            .sheet(isPresented: $picker.managing) {
                SnippetListView()
                    .environment(\.palette, p)
                    .presentationBackground(p.canvas.color)
            }
            .onAppear { picker.controls = controls }
            .onChange(of: session.state) { _, state in
                if state != .running { picker.close() }
            }
            #if DEBUG
            .task { await applyDebugState() }
            #endif
    }

    #if DEBUG
    /// -debugSnippetPicker, -debugSnippetSearch, -debugSnippetSend, -debugSnippetInsert.
    private func applyDebugState() async {
        let wantsPicker = LaunchOptions.snippetPicker || LaunchOptions.snippetSearch != nil
        let toSend = LaunchOptions.snippetSend ?? LaunchOptions.snippetInsert
        guard wantsPicker || toSend != nil else { return }
        // Until the session is running and the prompt has settled.
        for _ in 0..<300 where session.state != .running {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        picker.controls = controls
        if let name = toSend {
            if let snippet = snippets.snippet(named: name) {
                controls.send(snippet, insertOnly: LaunchOptions.snippetSend == nil)
            } else {
                NSLog("Clack: -debugSnippetSend %@: no snippet by that name", name)
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        if wantsPicker {
            picker.open()
            if let search = LaunchOptions.snippetSearch { picker.query = search }
            try? await Task.sleep(nanoseconds: 500_000_000)
            switch LaunchOptions.snippetPickerThen {
            case "new": picker.editing = .new
            case "manage": picker.managing = true
            default: break
            }
        }
    }
    #endif
}

/// The panel: header (X, title, the list, New), search once the list is long, the
/// snippets (name and a dimmed line of what each sends), and how to skip Return.
private struct SnippetPickerPanel: View {
    @ObservedObject var picker: SnippetPicker
    let listHeight: CGFloat
    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.palette) private var p
    @FocusState private var searchFocused: Bool
    @AccessibilityFocusState private var titleFocused: Bool
    @State private var rowsHeight: CGFloat = 0

    private var showsSearch: Bool {
        snippets.snippets.count > SnippetFilter.searchThreshold || !picker.query.isEmpty
    }

    private var shown: [Snippet] { SnippetFilter.filter(snippets.snippets, query: picker.query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if snippets.snippets.isEmpty {
                empty
            } else {
                if showsSearch {
                    searchField
                        .padding(.horizontal, Space.l)
                        .padding(.bottom, Space.s)
                }
                list
                Text("Tap to send. Touch and hold to type it without Return.")
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.l)
                    .padding(.top, Space.s)
                    .padding(.bottom, Space.l)
            }
        }
        .frame(maxWidth: 520)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.s)
        .padding(.bottom, Space.s)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { picker.close() }
        .onAppear { titleFocused = true }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var header: some View {
        HStack(spacing: Space.xs) {
            CloseButton(label: "Close snippets") { picker.close() }
            Text("Snippets")
                .font(.headline)
                .foregroundStyle(p.text.color)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Spacer(minLength: Space.s)
            if !snippets.snippets.isEmpty {
                Button { picker.managing = true } label: { Image(systemName: "list.bullet") }
                    .buttonStyle(IconButtonStyle())
                    .accessibilityLabel("Edit snippets")
                    .accessibilityHint("Opens the list to edit, delete and reorder")
            }
            Button { picker.editing = .new } label: { Label("New", systemImage: "plus") }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                .accessibilityLabel("New snippet")
        }
        .padding(.leading, Space.xs)
        .padding(.trailing, Space.m)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.xs)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Save commands you type often here, then send one with a tap.")
                .font(.subheadline)
                .foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            Button { picker.editing = .new } label: {
                Label("New snippet", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .primary))
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.l)
    }

    private var searchField: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(p.textSecondary.color)
                .accessibilityHidden(true)
            TextField("Search snippets", text: $picker.query,
                      prompt: Text("Search snippets").foregroundStyle(p.textTertiary.color))
                .font(Typeface.mono(15, relativeTo: .body))
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit {
                    // Return on a single match sends it.
                    if shown.count == 1 { picker.send(shown[0]) }
                }
            if !picker.query.isEmpty {
                Button { picker.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(p.textTertiary.color)
                    .accessibilityLabel("Clear search")
            }
        }
        .modifier(FieldWell(focused: searchFocused, problem: false))
    }

    private var list: some View {
        // As tall as the rows, up to `listHeight`, then it scrolls.
        ScrollView {
            rows
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: RowsHeightKey.self, value: geometry.size.height)
                })
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(listHeight, max(rowsHeight, 52)))
        .onPreferenceChange(RowsHeightKey.self) { rowsHeight = $0 }
        .overlay(alignment: .top) {
            Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1)
        }
    }

    @ViewBuilder private var rows: some View {
        let list = shown
        VStack(spacing: 0) {
            if list.isEmpty {
                Text("No snippet matches \u{201C}\(picker.query)\u{201D}.")
                    .font(.subheadline)
                    .foregroundStyle(p.textSecondary.color)
                    .padding(Space.l)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array(list.enumerated()), id: \.element.id) { index, snippet in
                if index > 0 { CardDivider() }
                SnippetPickerRow(snippet: snippet,
                                 send: { picker.send(snippet) },
                                 insert: { picker.send(snippet, insertOnly: true) },
                                 edit: { picker.editing = .edit(snippet) })
            }
        }
    }
}

/// One snippet in the panel: tap sends; touch and hold for "type without Return" and Edit.
private struct SnippetPickerRow: View {
    let snippet: Snippet
    let send: () -> Void
    let insert: () -> Void
    let edit: () -> Void
    @Environment(\.palette) private var p

    /// No second line when it would only repeat the title (no name, one line).
    private var showsPreview: Bool {
        !(snippet.name.trimmingCharacters(in: .whitespaces).isEmpty && snippet.lineCount <= 1)
    }

    var body: some View {
        Button(action: send) {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(snippet.title)
                        .font(Typeface.mono(15, .medium, relativeTo: .body))
                        .foregroundStyle(p.text.color)
                        .lineLimit(1)
                    if showsPreview {
                        Text(verbatim: snippet.preview)
                            .font(Typeface.mono(12, relativeTo: .caption))
                            .foregroundStyle(p.textTertiary.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
                if snippet.pressReturn {
                    Image(systemName: "return")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(p.textSecondary.color)
                        .frame(width: 26, height: 22)
                        .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(p.raised.color))
                        .overlay(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
                            .strokeBorder(p.stroke.color, lineWidth: 1))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowStyle())
        .contextMenu {
            Button(action: send) {
                Label(snippet.pressReturn ? "Send and press Return" : "Send", systemImage: "paperplane")
            }
            Button(action: insert) { Label("Type without Return", systemImage: "text.cursor") }
            Divider()
            Button(action: edit) { Label("Edit", systemImage: "pencil") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(snippet.title + (showsPreview ? ", " + snippet.preview : ""))
        .accessibilityHint(snippet.pressReturn ? "Sends it and presses Return" : "Types it without pressing Return")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Type without Return", insert)
        .accessibilityAction(named: "Edit", edit)
    }
}

private struct RowsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A row that lights up (raised fill) while pressed.
private struct PickerRowStyle: ButtonStyle {
    @Environment(\.palette) private var p

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? p.raised.color : Color.clear)
            .animation(configuration.isPressed ? nil : .easeOut(duration: Motion.release), value: configuration.isPressed)
    }
}
