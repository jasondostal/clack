import ClackRex
import SwiftUI

struct RexPicker: View {
    let host: String
    let browser: RexBrowser
    let sessions: [RexSession]
    let origin: RexPane?
    let lastOpened: RexLocation?
    let returning: RexLocation?
    let isOpen: (RexPane) -> Bool
    let close: () -> Void
    let choose: (RexSelection) -> Void
    @Environment(\.palette) private var p
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var confirmation: ConfirmationRequest?
    @State private var preview: RexPane?
    @State private var newWindowIn: RexSession?
    @State private var naming = false
    @State private var name = ""
    @State private var refreshing = false
    @State private var failed = false
    @State private var search = ""
    @State private var showOther = false
    @State private var waitingOnly = false
    @FocusState private var searching: Bool

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var longList: Bool { sessions.reduce(0) { $0 + max(1, $1.panes.count) } >= 6 }
    private var canSearch: Bool { !search.isEmpty || searching || longList }
    private var waitingCount: Int {
        sessions.reduce(0) { count, session in
            count + session.panes.lazy.filter { $0.status?.state == .blocked }.count
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.s) {
                    if !searching {
                        Text(waitingOnly ? "Waiting for you" : "Rex sessions")
                            .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    }
                    if let returning, let message = returnMessage(for: returning) {
                        Text(message).font(.subheadline).foregroundStyle(p.textSecondary.color)
                    }
                    if failed { FieldProblem(text: "Couldn’t refresh. Showing the last list.") }
                    if canSearch { searchField }
                    directory
                    if verticalSize == .compact { newSession }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.bottom, Space.l)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await reload() }
            if verticalSize != .compact && !searching {
                newSession.padding(.horizontal, Space.gutter).padding(.vertical, Space.s)
            }
        }
        .foregroundStyle(p.text.color)
        .canvasBackground()
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
        .confirmationPanel($confirmation)
        .sheet(item: $preview) { pane in
            RexPreview(pane: pane, isOpen: isOpen(pane), load: { try await browser.preview(pane) },
                       open: { choose(.attach(pane)) })
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(newWindowIn == nil ? "New Rex session" : "New Rex window", isPresented: $naming) {
            TextField(newWindowIn == nil ? "Session name (optional)" : "Window name (optional)", text: $name)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if let session = newWindowIn { choose(.newWindow(sessionID: session.id, name: label)) }
                else { choose(.create(label)) }
            }
            .disabled(name.unicodeScalars.count > 128)
        } message: {
            if let session = newWindowIn {
                Text("Start a shell in “\(session.name)” on \(host). Leave the name blank for Rex to choose one.")
            } else {
                Text("Start a new shell on \(host). Leave the name blank for Rex to choose one.")
            }
        }
    }

    private func returnMessage(for location: RexLocation) -> String? {
        guard let pane = sessions.flatMap(\.panes).first(where: { RexLocation($0) == location }) else {
            return "Your last pane is gone. Choose another or start a session."
        }
        return pane.owner == nil ? nil : "Your last pane is in use. Preview it or choose another."
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            Button(action: close) { Image(systemName: "chevron.left") }
                .accessibilityLabel(origin == nil ? "Cancel connection" : "Back to terminal")
            Text(verbatim: host).font(.headline).lineLimit(1).truncationMode(.middle)
            Spacer()
            let waiting = waitingCount
            if waitingOnly || (longList && waiting > 0) {
                Button { waitingOnly.toggle() } label: {
                    Image(systemName: "hand.raised.fill")
                }
                .buttonStyle(IconButtonStyle(prominent: waitingOnly))
                .overlay(alignment: .topTrailing) {
                    if !waitingOnly { AttentionBadge(count: waiting).allowsHitTesting(false) }
                }
                .accessibilityLabel(waitingOnly ? "Show all panes" : "Show waiting panes")
                .accessibilityValue(waiting == 1 ? "1 pane waiting" : "\(waiting) panes waiting")
                .accessibilityAddTraits(waitingOnly ? .isSelected : [])
            }
            Button { Task { await reload() } } label: {
                if refreshing { ProgressView() } else { Image(systemName: "arrow.clockwise") }
            }
            .disabled(refreshing)
            .accessibilityLabel("Refresh Rex sessions")
        }
        .buttonStyle(IconButtonStyle())
        .padding(.horizontal, Space.m)
        .padding(.vertical, verticalSize == .compact ? 0 : Space.s)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    @MainActor private func reload() async {
        guard !refreshing, preview == nil, confirmation == nil, !naming else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try await browser.reload()
            failed = false
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private var searchField: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(p.textSecondary.color)
            TextField("Find a pane", text: $search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($searching).submitLabel(.search).onSubmit { searching = false }
            if searching || !search.isEmpty {
                Button { search = ""; searching = false } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(p.textSecondary.color)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .modifier(FieldWell(focused: searching, problem: false))
    }

    @ViewBuilder private var directory: some View {
        if sessions.isEmpty {
            Text("No sessions yet. Start a shell here and it’ll stay on \(host) when you detach.")
                .foregroundStyle(p.textSecondary.color)
        } else {
            let results = RexDirectory(sessions, query: query, waitingOnly: waitingOnly)
            if results.groups.isEmpty && results.other.isEmpty {
                if waitingOnly && waitingCount == 0 {
                    Text("No panes are waiting.").foregroundStyle(p.textSecondary.color).padding(.top, Space.l)
                    Button("Show all panes") { waitingOnly = false }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary))
                } else {
                    Text("No matching panes").foregroundStyle(p.textSecondary.color).padding(.top, Space.l)
                }
            }
            ForEach(results.groups) { group in
                section(group, needsID: results.needsID(group.session))
            }
            if !results.other.isEmpty {
                otherSessions(results)
            }
            if !results.groups.isEmpty && query.isEmpty {
                Label("Preview without resizing. Open a pane to fit it to this phone.", systemImage: "eye")
                    .font(.footnote).foregroundStyle(p.textSecondary.color)
                    .padding(.top, Space.s)
            }
        }
    }

    private func otherSessions(_ results: RexDirectory) -> some View {
        let collapsed = !results.groups.isEmpty && query.isEmpty
        let title = "Sessions without terminals (\(results.other.count))"
        return VStack(alignment: .leading, spacing: Space.xs) {
            if collapsed {
                Button { showOther.toggle() } label: {
                    HStack {
                        Text(verbatim: title)
                        Spacer()
                        Image(systemName: showOther ? "chevron.up" : "chevron.down")
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(PressDimStyle())
                .accessibilityValue(showOther ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("rex-other-sessions")
            } else {
                Text("Start a new window in an existing session.")
                    .font(.subheadline).padding(.top, Space.s)
            }
            if showOther || !collapsed {
                ForEach(results.other) { session in
                    Button { start(in: session) } label: {
                        HStack(spacing: Space.s) {
                            Text(verbatim: session.name.isEmpty ? "Session" : session.name)
                                .font(.headline).foregroundStyle(p.text.color)
                                .lineLimit(2).truncationMode(.middle)
                            if results.needsID(session) { shortID(session.id) }
                            Spacer(minLength: 0)
                            Image(systemName: "plus.rectangle").frame(width: 44)
                        }
                        .padding(.leading, Space.l)
                        .frame(minHeight: 48)
                        .cardBackground().contentShape(Rectangle())
                    }
                    .buttonStyle(PressDimStyle())
                    .accessibilityHint("Starts a new terminal window in this Rex session")
                }
            }
        }
        .foregroundStyle(p.textSecondary.color)
        .disabled(refreshing)
    }

    private func section(_ group: RexDirectory.Group, needsID: Bool) -> some View {
        let session = group.session
        let panes = group.panes
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s) {
                Text(verbatim: session.name.isEmpty ? "Session" : session.name)
                    .font(.headline).lineLimit(2).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                if needsID {
                    shortID(session.id)
                }
                Spacer(minLength: 0)
                Button { start(in: session) } label: {
                    Image(systemName: "plus.rectangle")
                        .font(.body.weight(.medium)).foregroundStyle(p.textSecondary.color)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityLabel("New window in \(session.name)")
                .accessibilityHint("Starts another shell in this Rex session")
            }
            VStack(spacing: 0) {
                ForEach(panes) { pane in
                    if pane.id != panes.first?.id { CardDivider() }
                    let ambiguous = session.panes.contains { other in
                        other.id != pane.id && other.paneTitle == pane.paneTitle && other.subtitle == pane.subtitle
                    }
                    row(pane, ambiguous: ambiguous)
                }
            }
            .cardBackground()
        }
        .disabled(refreshing)
    }

    private func shortID(_ id: String) -> some View {
        Text(verbatim: String(id.suffix(6)))
            .accessibilityLabel("ID ending in " + String(id.suffix(6)))
            .font(Typeface.mono(12, relativeTo: .caption)).foregroundStyle(p.textTertiary.color)
    }

    private func start(in session: RexSession? = nil) {
        searching = false
        name = ""
        newWindowIn = session
        naming = true
    }

    private var newSession: some View {
        Button { start() } label: {
            Label("New Rex session", systemImage: "plus").frame(maxWidth: .infinity)
        }
        .buttonStyle(KeycapButtonStyle(kind: sessions.allSatisfy { $0.panes.isEmpty } ? .primary : .secondary))
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .disabled(refreshing)
    }

    private func row(_ pane: RexPane, ambiguous: Bool) -> some View {
        let here = isOpen(pane)
        let current = here && origin?.sessionID == pane.sessionID && origin?.id == pane.id && origin?.owner == pane.owner
        return HStack(spacing: 0) {
            Button {
                searching = false
                guard pane.owner != nil && !here else { choose(.attach(pane)); return }
                confirmation = pane.takeover { choose(.attach(pane)) }
            } label: {
                HStack(spacing: Space.m) {
                    if !typeSize.isAccessibilitySize {
                        Image(systemName: here ? "arrow.turn.up.left" : "terminal")
                            .foregroundStyle(p.accent.color).frame(width: 22)
                    }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        AdaptiveStack(spacing: Space.s) {
                            Text(verbatim: pane.paneTitle)
                                .font(Typeface.mono(16, .semibold, relativeTo: .body))
                                .lineLimit(2).truncationMode(.middle)
                            if ambiguous { shortID(pane.id) }
                        }
                        if !pane.subtitle.isEmpty {
                            Text(verbatim: pane.subtitle)
                                .font(Typeface.mono(12, relativeTo: .caption))
                                .foregroundStyle(p.textSecondary.color)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                        }
                        if let status = pane.status {
                            Label(status.caption, systemImage: status.symbol)
                                .font(.caption.weight(.medium)).foregroundStyle(status.color(in: p))
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let lastOpened, !here, RexLocation(pane) == lastOpened,
                           sessions.count > 1 || sessions.first?.panes.count != 1 {
                            Label("Last opened", systemImage: "clock.arrow.circlepath")
                                .font(.caption).foregroundStyle(p.textSecondary.color)
                        }
                        if current {
                            Label("Current pane", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium)).foregroundStyle(p.live.color)
                        } else if pane.owner != nil {
                            Label(here ? "Open in Clack" : "In use", systemImage: here ? "iphone" : "display")
                                .font(.caption.weight(.medium)).foregroundStyle(here ? p.live.color : p.stalled.color)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, Space.l).padding(.trailing, Space.s).padding(.vertical, Space.m)
                .frame(minHeight: 54).contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .accessibilityIdentifier("rex-" + pane.id)
            .accessibilityHint(here ? "Returns to this session" :
                               pane.owner == nil ? "Opens and resizes this pane" : "Asks before taking over")
            Button {
                searching = false
                preview = pane
            } label: {
                Image(systemName: "eye").font(.body)
                    .foregroundStyle(p.text.color)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .padding(.trailing, Space.xs)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityIdentifier("preview-" + pane.id)
            .accessibilityLabel("Preview \(pane.breadcrumb)")
            .accessibilityHint("Reads recent output without resizing or taking control")
        }
    }
}
