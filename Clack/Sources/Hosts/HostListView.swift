import ClackTransport
import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var activity: HostActivityStore
    @EnvironmentObject private var resume: ResumeCoordinator
    /// The open sessions (a strip of cards at the top; a pill on their hosts' cards).
    @EnvironmentObject private var sessions: SessionManager
    /// Opens a session, or returns to the host's open one.
    let openSession: (SessionTarget) -> Void
    /// The panel (sheet) on screen. Owned by the root so launch options can open one.
    @Binding var panel: Panel?
    /// A quick-connect host that worked, offered for saving.
    @Binding var saveOffer: HostProfile?

    @State private var confirmation: ConfirmationRequest?
    @State private var errorMessage: String?
    @State private var errorTitle = "Couldn't save"
    /// Reordering: cards show drag handles, a tap no longer connects.
    @State private var reordering = false
    /// Opened once the quick-connect panel has finished closing.
    @State private var pendingSession: SessionTarget?
    /// The last import, offered for undoing until dismissed.
    @State private var lastImport: HostImportReceipt?
    /// Text entered in host search.
    @State private var query = ""
    /// Search is open: its field takes Quick connect's place, and the cards above the
    /// hosts (open sessions, offers) step aside until it closes.
    @State private var searchOpen = false
    @FocusState private var searchFocused: Bool
    /// Collapsed group sections, this device only (HostGroupCollapse).
    @AppStorage(HostGroupCollapse.key) private var collapsedText = ""
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    enum Panel: Identifiable {
        case newHost
        case editHost(HostProfile)
        /// New host prefilled from a quick-connect session.
        case saveHost(HostProfile)
        case quickConnect(prefill: String)
        case keys
        case knownHosts
        case snippets
        case settings
        /// The file browser for a saved host, or the demo tree.
        case files(FilesTarget)
        /// A host's port forwards (live state while a session to it is up).
        case forwards(HostProfile)
        /// Import from SSH config, with text to start from (a file opened elsewhere).
        case importConfig(String)
        /// A group's new name.
        case renameGroup(String)
        /// A new group for a host (its card's Group menu).
        case newGroup(UUID)

        var id: String {
            switch self {
            case .newHost: return "new"
            case .editHost(let host): return "edit-" + host.id.uuidString
            case .saveHost(let host): return "save-" + host.id.uuidString
            case .quickConnect: return "quick"
            case .keys: return "keys"
            case .knownHosts: return "known"
            case .snippets: return "snippets"
            case .settings: return "settings"
            case .files(.host(let host)): return "files-" + host.id.uuidString
            case .files(.demo): return "files-demo"
            case .forwards(let host): return "forwards-" + host.id.uuidString
            case .importConfig: return "import"
            case .renameGroup(let name): return "rename-group-" + name
            case .newGroup(let id): return "new-group-" + id.uuidString
            }
        }
    }

    var body: some View {
        Group {
            if hosts.hosts.isEmpty && saveOffer == nil && resume.parked.isEmpty && resume.notice == nil
                && sessions.sessions.isEmpty {
                GeometryReader { geometry in
                    ScrollView {
                        VStack(spacing: 0) {
                            header
                            Spacer(minLength: Space.xl)
                            EmptyHostsView(addHost: { panel = .newHost },
                                           quickConnect: { panel = .quickConnect(prefill: "") },
                                           demo: { openSession(.demo) },
                                           importConfig: { panel = .importConfig("") })
                            Spacer(minLength: Space.xl)
                            Spacer(minLength: 0)
                        }
                        // Fill the screen so the empty state sits a little above the middle.
                        .frame(minHeight: geometry.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                list
            }
        }
        .canvasBackground()
        .sheet(item: $panel, onDismiss: openPendingSession) { panel in
            Group {
                switch panel {
                case .newHost: HostEditorView(original: nil)
                case .editHost(let host): HostEditorView(original: host)
                case .saveHost(let host): HostEditorView(original: nil, template: host)
                case .quickConnect(let prefill):
                    QuickConnectView(initialText: prefill) { pendingSession = .quick($0) }
                case .keys: KeyListView()
                case .knownHosts: KnownHostsView()
                case .snippets: SnippetListView()
                case .settings: SettingsView()
                case .files(let target): FileBrowserView(target: target)
                case .forwards(let host): ForwardsPanelView(host: host, session: Self.debugForwardSession(for: host))
                case .importConfig(let text):
                    SSHConfigImportView(initialText: text, startsOnPreview: !text.isEmpty) { receipt in
                        lastImport = receipt.isEmpty ? nil : receipt
                    }
                case .renameGroup(let name):
                    GroupNameView(title: "Rename group", initial: name, existing: hosts.groupNames, confirmTitle: "Rename") { new in
                        renameGroup(name, to: new)
                    }
                case .newGroup(let id):
                    GroupNameView(title: "New group", initial: "", existing: hosts.groupNames, confirmTitle: "Add") { name in
                        setGroup(name, for: id)
                    }
                }
            }
            .environment(\.palette, p)
            .presentationBackground(p.canvas.color)
        }
        .confirmationPanel($confirmation)
        #if DEBUG
        .overlay { JumpPromptPreview() }
        .task { await applyHostsDebugState() }
        #endif
        .alert(errorTitle, isPresented: Binding(get: { errorMessage != nil },
                                                set: { if !$0 { errorMessage = nil; errorTitle = "Couldn't save" } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func openPendingSession() {
        guard let target = pendingSession else { return }
        pendingSession = nil
        openSession(target)
    }

    // MARK: Header

    /// Title, the one primary action (add), and everything else behind one labelled menu.
    private var header: some View {
        HStack(alignment: .center, spacing: Space.xs) {
            Text("Hosts")
                .font(.largeTitle.weight(.bold))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(p.text.color)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            if reordering {
                Button("Done") { withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { reordering = false } }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .padding(.trailing, Space.s)
                    .accessibilityHint("Stops reordering")
            } else {
            if offersSearch && !searchOpen {
                Button(action: openSearch) { Image(systemName: "magnifyingglass") }
                    .buttonStyle(IconButtonStyle())
                    .accessibilityLabel("Search hosts")
            }
            Button { panel = .settings } label: { Image(systemName: "gearshape") }
                .buttonStyle(IconButtonStyle())
                .accessibilityLabel("Settings")
            Menu {
                Button { panel = .quickConnect(prefill: "") } label: { Label("Quick connect", systemImage: "bolt") }
                Button { panel = .importConfig("") } label: {
                    Label("Import from SSH config", systemImage: "square.and.arrow.down.on.square")
                }
                Button { openSession(.demo) } label: { Label("Demo session", systemImage: "terminal") }
                Button { panel = .files(.demo) } label: { Label("Demo files", systemImage: "folder") }
                Divider()
                Button { panel = .keys } label: { Label("Keys", systemImage: "key") }
                Button { panel = .knownHosts } label: { Label("Known hosts", systemImage: "checkmark.shield") }
                Button { panel = .snippets } label: { Label("Snippets", systemImage: SnippetsKey.symbol) }
                if hosts.hosts.count > 1 {
                    Divider()
                    Button {
                        closeSearch()
                        withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { reordering = true }
                    } label: {
                        Label("Reorder hosts", systemImage: "arrow.up.arrow.down")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(IconButtonStyle())
            .accessibilityLabel("More")
            .accessibilityHint("Quick connect, import from SSH config, demo session, keys, known hosts, snippets and reordering")
            Button { panel = .newHost } label: { Image(systemName: "plus") }
                .buttonStyle(IconButtonStyle(prominent: true))
                .accessibilityLabel("Add host")
            }
        }
        .padding(.leading, Space.gutter)
        .padding(.trailing, Space.s)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xs)
    }

    /// Looks like a prompt waiting for an address; opens quick connect.
    private var quickConnectBar: some View {
        Button { panel = .quickConnect(prefill: "") } label: {
            HStack(spacing: Space.s) {
                Image(systemName: "bolt.fill")
                    .font(.subheadline)
                    .foregroundStyle(p.accent.color)
                Text("Quick connect")
                    .font(.body.weight(.medium))
                    .foregroundStyle(p.text.color)
                Spacer(minLength: Space.s)
                if !typeSize.isAccessibilitySize {
                    Text("user@host")
                        .font(Typeface.mono(13, relativeTo: .subheadline))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold)).foregroundStyle(p.accent.color)
                }
            }
            .padding(.vertical, Space.s)
            .padding(.horizontal, Space.m)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.accent.color.opacity(0.11)))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(p.accent.color.opacity(0.22), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel("Quick connect")
        .accessibilityHint("Connect once to user at host without saving it")
    }

    // MARK: List

    private var list: some View {
        List {
            Group {
                header
                if reordering {
                    SectionNote("Drag a card by its handle to move it. Done when finished.", symbol: "arrow.up.arrow.down")
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                } else if searchOpen {
                    searchRow
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                } else {
                    quickConnectBar
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                }
                if let offer = saveOffer, !reordering, !searchOpen {
                    saveOfferCard(offer)
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                }
                if let receipt = lastImport, !reordering, !searchOpen {
                    importCard(receipt)
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                }
                if !reordering, !searchOpen {
                    OpenSessionsStrip(manager: sessions, open: { sessions.show($0) }, end: confirmEnd)
                    suspendedSessions
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            hostRows
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .environment(\.editMode, .constant(reordering ? .active : .inactive))
        .onChange(of: hosts.hosts.count) { _, count in
            if count < 2 { reordering = false }
            if count == 0 { closeSearch() }
        }
        #if DEBUG
        .task {
            if LaunchOptions.reorder { reordering = true }
            if let name = LaunchOptions.deleteHost {
                try? await Task.sleep(nanoseconds: 800_000_000)
                if let host = hosts.host(matching: name) { confirmDelete(host) }
            }
            if let name = LaunchOptions.forwardsPanel {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let host = hosts.host(matching: name) { panel = .forwards(host) }
            }
        }
        #endif
    }

    // MARK: Hosts, groups, search

    private var collapsed: Set<String> { HostGroupCollapse.decode(collapsedText) }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Make search available as soon as there is a choice of hosts.
    private var offersSearch: Bool {
        !reordering && hosts.hosts.count > HostFilter.searchThreshold
    }

    private func openSearch() {
        withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) { searchOpen = true }
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            searchFocused = true
        }
    }

    private func closeSearch() {
        searchFocused = false
        withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) {
            query = ""
            searchOpen = false
        }
    }

    private var searchResults: [HostProfile] {
        HostFilter.filter(hosts.hosts, query: query, jumpName: { host in host.jumpHostID.flatMap { hosts.host(id: $0)?.displayName } })
    }

    /// The cards: search results (flat), the plain list, or group sections (ungrouped first).
    @ViewBuilder private var hostRows: some View {
        if searching {
            let results = searchResults
            if results.isEmpty {
                Text("No host matches \u{201C}\(query.trimmingCharacters(in: .whitespaces))\u{201D}. Search looks at names, addresses, users, groups and jump hosts.")
                    .font(.subheadline)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.gutter)
                    .padding(.vertical, Space.s)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            ForEach(results) { host in card(host) }
        } else if !hosts.hosts.contains(where: { $0.group != nil }) {
            ForEach(hosts.hosts) { host in card(host) }
                .onMove { source, destination in
                    do { try hosts.move(fromOffsets: source, toOffset: destination) } catch { errorMessage = error.localizedDescription }
                }
        } else {
            let collapsed = self.collapsed
            ForEach(HostSections.sections(hosts.hosts)) { section in
                if let group = section.group {
                    HostGroupHeader(name: group, count: section.hosts.count, collapsed: collapsed.contains(group) && !reordering,
                                    reordering: reordering,
                                    toggle: { toggleCollapsed(group) },
                                    rename: { panel = .renameGroup(group) },
                                    delete: { confirmDeleteGroup(group, count: section.hosts.count) })
                        .padding(.horizontal, Space.gutter)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                }
                if section.group.map({ !collapsed.contains($0) || reordering }) ?? true {
                    ForEach(section.hosts) { host in card(host) }
                        .onMove { source, destination in
                            do { try hosts.move(inGroup: section.group, fromOffsets: source, toOffset: destination) } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                }
            }
        }
    }

    private func card(_ host: HostProfile) -> some View {
        let open = sessions.session(for: .host(host))
        let rex = host.openingWith(.rex)
        let hasRexTab = sessions.session(for: .host(rex)) != nil
        let previous = hasRexTab ? nil : activity.lastRexPane[host.id]
        return HostCard(host: host, lastConnected: activity.lastConnected(host.id),
                        reordering: reordering,
                        openSession: open.map(sessions.summary),
                        jumpNote: JumpRouteText.cardNote(for: host, lookup: { hosts.host(id: $0) }),
                        connect: { openSession(.host(host)) },
                        openWith: { openSession(.host(host.openingWith($0))) },
                        edit: { panel = .editHost(host) },
                        duplicate: { duplicate(host) },
                        delete: { confirmDelete(host) },
                        files: { panel = .files(.host(host)) },
                        newSession: open != nil && host.carrier != .rex ? { openNewSession(.host(host)) } : nil,
                        rexPanes: hasRexTab ? { openNewSession(.host(rex)) } : nil,
                        returnToPane: previous.map { location in { returnToPane(rex, location) } },
                        endSession: open.map { controller in { confirmEnd(controller) } },
                        forwards: host.carrier == .rex || host.forwards.isEmpty ? nil : { panel = .forwards(host) },
                        groups: hosts.groupNames,
                        setGroup: { setGroup($0, for: host.id) },
                        newGroup: { panel = .newGroup(host.id) })
            .padding(.horizontal, Space.gutter)
            .padding(.vertical, Space.xs + 1)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { confirmDelete(host) } label: { Label("Delete", systemImage: "trash") }
                    .tint(p.error.color.opacity(0.85))
                Button { panel = .editHost(host) } label: { Label("Edit", systemImage: "pencil") }
                    .tint(p.stroke.color)
            }
    }

    private var searchField: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(p.textSecondary.color)
                .accessibilityHidden(true)
            TextField("Search hosts", text: $query,
                      prompt: Text("Search hosts").foregroundStyle(p.textTertiary.color))
                .font(Typeface.mono(15, relativeTo: .body))
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($searchFocused)
                .onSubmit {
                    // Return on a single match connects to it.
                    let results = searchResults
                    if searching, results.count == 1 {
                        searchFocused = false
                        openSession(.host(results[0]))
                    }
                }
                .accessibilityHint("Names, addresses, users, groups and jump hosts. Return connects when one host matches.")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(p.textTertiary.color)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Clear search")
            }
        }
        .modifier(FieldWell(focused: searchFocused, problem: false))
    }

    /// The search well and the X that closes search.
    private var searchRow: some View {
        HStack(spacing: Space.xs) {
            searchField
            CloseButton(label: "Close search", action: closeSearch)
                .padding(.trailing, -Space.s)
        }
    }

    private func toggleCollapsed(_ group: String) {
        var set = collapsed
        if set.contains(group) { set.remove(group) } else { set.insert(group) }
        withAnimation(Motion.animation(reduceMotion: Motion.reduceMotion)) {
            collapsedText = HostGroupCollapse.encode(set)
        }
    }

    private func setGroup(_ group: String?, for id: UUID) {
        do { try hosts.setGroup(group, for: id) } catch { errorMessage = error.localizedDescription }
    }

    private func renameGroup(_ old: String, to new: String) {
        do {
            try hosts.renameGroup(old, to: new)
            var set = collapsed
            if set.remove(old) != nil { set.insert(new) }
            collapsedText = HostGroupCollapse.encode(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func confirmDeleteGroup(_ group: String, count: Int) {
        confirmation = ConfirmationRequest(
            title: "Delete group \(group)?",
            message: count == 1 ? "Its host stays, ungrouped. Nothing else changes." : "Its \(count) hosts stay, ungrouped. Nothing else changes.",
            confirmTitle: "Delete group", confirmSymbol: "folder.badge.minus", destructive: true,
            confirm: {
                do {
                    try hosts.deleteGroup(group)
                    var set = collapsed
                    set.remove(group)
                    collapsedText = HostGroupCollapse.encode(set)
                } catch {
                    errorMessage = error.localizedDescription
                }
            })
    }

    /// "Imported 5 hosts", with Undo import (one step: the store takes it all back).
    private func importCard(_ receipt: HostImportReceipt) -> some View {
        let added = receipt.created.count, updated = receipt.replaced.count
        var title = added > 0 ? "Imported \(SSHConfigImportView.count(added, "host"))" : "Updated \(SSHConfigImportView.count(updated, "host"))"
        if added > 0, updated > 0 { title += ", updated \(updated)" }
        return VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .font(.title3)
                    .foregroundStyle(p.live.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("From your SSH config. Not what you expected? Undo takes it all back.")
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button { lastImport = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle())
                    .padding(.top, -Space.s)
                    .padding(.trailing, -Space.s)
                    .accessibilityLabel("Keep the import")
            }
            Button { undoImport(receipt) } label: {
                Label("Undo import", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        }
        .padding(Space.l)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(p.live.color.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func undoImport(_ receipt: HostImportReceipt) {
        do {
            try hosts.undoImport(receipt)
        } catch {
            errorTitle = "Couldn't undo"
            errorMessage = error.localizedDescription
            return
        }
        lastImport = nil
        for id in receipt.created {
            activity.forget(id)
            Task { try? await CredentialStore.shared.deletePassword(hostID: id) }
        }
        Haptics.key()
    }

    #if DEBUG
    /// -debugHostSearch, -debugImport, -debugImportUndo, -debugGroupName (HostsLaunchOptions.swift).
    private func applyHostsDebugState() async {
        try? await Task.sleep(nanoseconds: 600_000_000)
        if let search = LaunchOptions.hostSearch {
            searchOpen = true
            query = search
        }
        if LaunchOptions.importConfig != nil { panel = .importConfig("") }
        if LaunchOptions.importUndo {
            let plan = SSHConfigImporter.plan(SSHConfigImportView.debugSample, existing: hosts.hosts, keys: [])
            let changes = plan.changes(SSHImportChoices())
            lastImport = try? hosts.importHosts(created: changes.created, updated: changes.updated)
        }
        if let group = LaunchOptions.renameGroup { panel = .renameGroup(group) }
    }
    #endif


    /// Mosh sessions kept from an earlier run (see ResumeCoordinator), and what happened
    /// to one that was ended.
    @ViewBuilder private var suspendedSessions: some View {
        if let notice = resume.notice {
            ResumeNoticeCard(notice: notice) { resume.notice = nil }
                .padding(.horizontal, Space.gutter)
                .padding(.bottom, Space.s)
        }
        ForEach(resume.parked) { record in
            SuspendedSessionCard(record: record, isEnding: resume.ending.contains(record.id),
                                 resume: { openSession(.resumed(record)) },
                                 end: { resume.end(record) })
                .padding(.horizontal, Space.gutter)
                .padding(.bottom, Space.s)
        }
    }

    private func saveOfferCard(_ host: HostProfile) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(p.live.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("That worked. Save this host?")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username))
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button { saveOffer = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle())
                    .padding(.top, -Space.s)
                    .padding(.trailing, -Space.s)
                    .accessibilityLabel("Don't save")
            }
            Text(host.auth == .password
                 ? "One tap gets you back to it next time. The password you typed wasn't kept: add it in the editor to save it."
                 : "One tap gets you back to it next time.")
                .font(.footnote)
                .foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            AdaptiveStack(spacing: Space.s) {
                Button { saveOffer = nil } label: { Text("Not now").frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                Button {
                    saveOffer = nil
                    panel = .saveHost(host)
                } label: {
                    Label("Save host", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
            }
        }
        .padding(Space.l)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(p.live.color.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    /// An explicit return can also use Rex on a host saved for another protocol.
    private func returnToPane(_ host: HostProfile, _ location: RexLocation) {
        if sessions.open(.host(host), returnTo: location) == .full {
            errorTitle = "Too many sessions"
            errorMessage = SessionManager.fullMessage
        }
    }

    private func openNewSession(_ target: SessionTarget) {
        if sessions.open(target, newSession: true) == .full { errorTitle = "Too many sessions"; errorMessage = SessionManager.fullMessage }
    }

    /// Ending a live session asks first (it isn't on screen to see what is running); one
    /// that has already ended closes at once.
    private func confirmEnd(_ controller: SessionController) {
        guard SessionManager.isLive(controller) else {
            sessions.end(controller.id)
            return
        }
        confirmation = SessionManager.endConfirmation(for: controller) { [sessions] in sessions.end(controller.id) }
    }

    private func confirmDelete(_ host: HostProfile) {
        let title = host.name.isEmpty ? host.hostname : host.name
        let riders = hosts.hostsJumping(through: host.id).map(\.displayName)
        let message = riders.isEmpty ? "Its saved password is deleted too. Imported keys stay in Keys."
            : "It's the jump host for \(Self.list(riders)): they'll connect directly until you pick another under Connect through. Its saved password is deleted too. Imported keys stay in Keys."
        confirmation = ConfirmationRequest(
            title: "Delete \(title)?",
            message: message,
            detail: [HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)],
            confirmTitle: "Delete host", confirmSymbol: "trash", destructive: true,
            confirm: { delete(host) })
    }

    // MARK: Actions

    private func delete(_ host: HostProfile) {
        do {
            try hosts.delete(id: host.id)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        activity.forget(host.id)
        Task { try? await CredentialStore.shared.deletePassword(hostID: host.id) }
    }

    /// A copy right after the original, with its saved password (a key is shared, not copied).
    private func duplicate(_ host: HostProfile) {
        var copy = host
        copy.id = UUID()
        copy.name = Self.copyName(for: host.name.isEmpty ? host.hostname : host.name,
                                  taken: Set(hosts.hosts.map(\.name)))
        do {
            try hosts.insert(copy, after: host.id)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        Haptics.key()
        Task {
            if let password = try? await CredentialStore.shared.password(hostID: host.id) {
                try? await CredentialStore.shared.setPassword(password, hostID: copy.id)
            }
        }
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// Debug: -debugForwardsDemo YES shows a made-up live session in the forwards panel
    /// (screenshots without a server). nil otherwise: the panel looks up a real one.
    static func debugForwardSession(for host: HostProfile) -> ForwardSession? {
        #if DEBUG
        guard LaunchOptions.forwardsDemo else { return nil }
        return ForwardsDemo.session(for: host)
        #else
        return nil
        #endif
    }

    /// "nas copy", then "nas copy 2", …
    static func copyName(for name: String, taken: Set<String>) -> String {
        let base = name + " copy"
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

/// Dims while pressed (rows and bars that aren't keycaps).
struct PressDimStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(configuration.isPressed ? nil : .easeOut(duration: Motion.release), value: configuration.isPressed)
    }
}

/// One saved host. Tap connects; the trailing control or a long press has the rest.
struct HostCard: View {
    let host: HostProfile
    let lastConnected: Date?
    var reordering = false
    /// The host's open session, if it has one: the card says so, and a tap returns to it.
    var openSession: OpenSessionSummary? = nil
    /// "via bastion" under the address, for a host reached through a jump host.
    var jumpNote: String? = nil
    let connect: () -> Void
    let openWith: (Carrier) -> Void
    let edit: () -> Void
    let duplicate: () -> Void
    let delete: () -> Void
    /// Opens the file browser (SFTP). nil: no Files item.
    var files: (() -> Void)? = nil
    /// A second session to this host (offered while one is open).
    var newSession: (() -> Void)? = nil
    /// Also available for a Rex tab reached through Open with on an SSH or Mosh host.
    var rexPanes: (() -> Void)? = nil
    var returnToPane: (() -> Void)? = nil
    /// Ends its open session.
    var endSession: (() -> Void)? = nil
    /// Opens the host's port forwards panel. nil: no item (the host has none).
    var forwards: (() -> Void)? = nil
    /// The groups to offer in its Group menu, and what picking one (or None, or a new
    /// one) does. nil setGroup: no Group menu.
    var groups: [String] = []
    var setGroup: ((String?) -> Void)? = nil
    var newGroup: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    /// Last connected and sign-in method: side by side, stacked at accessibility sizes.
    private var footerLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
                                     : AnyLayout(HStackLayout(spacing: Space.m))
    }

    private var title: String { host.name.isEmpty ? host.hostname : host.name }
    private var endpoint: String {
        HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
    }
    private var authLabel: String {
        switch host.auth {
        case .password: return "Password"
        case .key: return "Key"
        }
    }
    private var authSymbol: String {
        switch host.auth {
        case .password: return "ellipsis.rectangle"
        case .key: return "key.horizontal"
        }
    }

    var body: some View {
        Button(action: { if !reordering { connect() } }) { content }
            .buttonStyle(CardButtonStyle())
            .disabled(reordering)
            .contextMenu { menuItems(includeConnect: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(openSession == nil ? "Connects" : "Returns to its open session")
            .accessibilityAddTraits(.isButton)
            .accessibilityActions {
                if let rexPanes { Button("Rex panes", action: rexPanes) }
                if let newSession { Button("New session", action: newSession) }
                if let returnToPane { Button(returnLabel, action: returnToPane) }
                ForEach(alternatives, id: \.value) { option in
                    Button("Open with \(option.title)") { openWith(option.value) }
                }
                if let endSession { Button(openSession?.closeLabel ?? "End session", action: endSession) }
                Button("Edit", action: edit)
                if let files { Button("Files", action: files) }
                Button("Duplicate", action: duplicate)
                Button("Delete", action: delete)
            }
            .overlay(alignment: .topTrailing) {
                if !reordering {
                    Menu { menuItems(includeConnect: false) } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.textSecondary.color)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More for \(title)")
                    .padding(.trailing, Space.xs)
                }
            }
    }

    private var accessibilityText: String {
        var parts = [title, "over " + host.carrier.rawValue, endpoint, authLabel]
        if let openSession { parts.append("session open, " + openSession.status.lowercased()) }
        if let jumpNote { parts.append(jumpNote) }
        if host.carrier != .rex, let command = host.startupCommand { parts.append("runs " + command) }
        parts.append(LastConnectedText.describe(lastConnected).lowercased())
        return parts.joined(separator: ", ")
    }

    private var alternatives: [ChoiceTiles<Carrier>.Option] {
        Carrier.choices.filter { $0.value != host.carrier }
    }

    private var returnLabel: String {
        host.carrier == .rex ? "Return to last pane" : "Return to last Rex pane"
    }

    private var protocolMenu: some View {
        Menu {
            Section("This connection only") {
                ForEach(alternatives, id: \.value) { option in
                    Button { openWith(option.value) } label: {
                        Text(verbatim: option.title)
                        if option.value == .rex {
                            Text("Experimental")
                        } else if option.value == .mosh {
                            Text(host.jumpHostID == nil ? "Requires mosh-server" : "UDP connects directly")
                        } else {
                            Text("Plain shell")
                        }
                        Image(systemName: option.symbol)
                    }
                }
            }
        } label: {
            Label("Open with", systemImage: "arrow.triangle.branch")
        }
    }

    @ViewBuilder private func menuItems(includeConnect: Bool) -> some View {
        if includeConnect {
            if openSession != nil {
                Button(action: connect) { Label("Return to session", systemImage: "arrow.uturn.forward") }
            } else {
                Button(action: connect) { Label("Connect", systemImage: "play") }
            }
        }
        if let rexPanes {
            Button(action: rexPanes) { Label("Rex panes", systemImage: "rectangle.split.2x2") }
        }
        if let newSession {
            Button(action: newSession) {
                Label("New session", systemImage: "plus.square.on.square")
            }
        }
        if let returnToPane {
            Button(action: returnToPane) { Label(returnLabel, systemImage: "arrow.uturn.forward") }
        }
        protocolMenu
        if let endSession {
            Button(role: host.carrier == .rex ? nil : .destructive, action: endSession) {
                Label(openSession?.closeLabel ?? "End session",
                      systemImage: host.carrier == .rex ? "rectangle.portrait.and.arrow.right" : "stop.circle")
            }
            Divider()
        }
        if let files {
            Button(action: files) { Label("Files", systemImage: "folder") }
        }
        if let forwards {
            Button(action: forwards) { Label("Port forwards", systemImage: "arrow.left.arrow.right") }
        }
        Button(action: edit) { Label("Edit", systemImage: "pencil") }
        Button(action: duplicate) { Label("Duplicate", systemImage: "plus.square.on.square") }
        if let setGroup {
            Menu {
                Button { setGroup(nil) } label: {
                    if host.group == nil { Label("None", systemImage: "checkmark") } else { Text("None") }
                }
                ForEach(groups, id: \.self) { name in
                    Button { setGroup(name) } label: {
                        if host.group == name { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
                if let newGroup {
                    Divider()
                    Button(action: newGroup) { Label("New group\u{2026}", systemImage: "plus") }
                }
            } label: {
                Label("Group", systemImage: "folder")
            }
        }
        Divider()
        Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            let titleLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
                : AnyLayout(HStackLayout(spacing: Space.s))
            titleLayout {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(p.text.color)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                HStack(spacing: Space.xs) {
                    CarrierBadge(host.carrier)
                    if let openSession { OpenSessionPill(summary: openSession) }
                }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            .padding(.trailing, reordering ? 0 : 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(endpoint)
                .font(Typeface.mono(14, relativeTo: .subheadline))
                .foregroundStyle(p.textSecondary.color)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .truncationMode(.middle)
                .padding(.top, Space.xs)
            if let jumpNote {
                Label(jumpNote, systemImage: "arrow.triangle.turn.up.right.diamond")
                    .labelStyle(TightLabelStyle())
                    .font(.footnote)
                    .foregroundStyle(host.jumpHostID != nil && jumpNote.contains("missing") ? p.error.color : p.textTertiary.color)
                    .lineLimit(1)
                    .padding(.top, Space.xxs)
            }
            if host.carrier != .rex, let command = host.startupCommand {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("$").foregroundStyle(p.accent.color)
                    Text(command).foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(Typeface.mono(13, relativeTo: .footnote))
                .padding(.horizontal, Space.s)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous).fill(p.canvas.color.opacity(0.6)))
                .padding(.top, Space.s)
            }
            footerLayout {
                Label(LastConnectedText.describe(lastConnected), systemImage: "clock")
                if !typeSize.isAccessibilitySize { Spacer(minLength: Space.s) }
                Label(authLabel, systemImage: authSymbol)
            }
            .font(.caption)
            .foregroundStyle(p.textSecondary.color)
            .labelStyle(TightLabelStyle())
            .padding(.top, Space.s)
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.m)
        .padding(.bottom, Space.m)
    }
}

/// A label with the icon closer to its text than the system's.
struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// A card that dips while pressed, like a key.
struct CardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        // Full opacity when disabled (reordering): the card is still the content.
        configuration.label
            .cardBackground(pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .animation(configuration.isPressed ? nil : .easeOut(duration: Motion.release), value: configuration.isPressed)
    }
}

/// First launch: one obvious action (add a host), two lighter ones.
struct EmptyHostsView: View {
    let addHost: () -> Void
    let quickConnect: () -> Void
    let demo: () -> Void
    var importConfig: (() -> Void)? = nil
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: Space.xl) {
            KeycapIllustration()
                .accessibilityHidden(true)
            VStack(spacing: Space.s) {
                Text("Add your first host")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(p.text.color)
                    .multilineTextAlignment(.center)
                Text("Save an SSH or mosh connection here, or try the terminal without a server.")
                    .font(.body)
                    .foregroundStyle(p.textSecondary.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: Space.m) {
                Button(action: addHost) {
                    Label("Add a host", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .primary))
                AdaptiveStack {
                    Button(action: quickConnect) {
                        Label("Quick connect", systemImage: "bolt").frame(maxWidth: .infinity)
                    }
                    Button(action: demo) {
                        Label("Try the demo", systemImage: "terminal").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                if let importConfig {
                    Button(action: importConfig) {
                        Label("Import from SSH config", systemImage: "square.and.arrow.down.on.square").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(p.textSecondary.color)
                    .frame(minHeight: 44)
                    .accessibilityHint("Turns the hosts in an SSH config file into saved hosts")
                }
            }
            .padding(.top, Space.s)
        }
        .padding(.horizontal, Space.xxl)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
    }
}

/// Three keycaps spelling the idea: a prompt waiting. Drawn, not an image.
struct KeycapIllustration: View {
    @Environment(\.palette) private var p

    var body: some View {
        HStack(alignment: .bottom, spacing: Space.s) {
            cap(Text("ssh"), face: p.cap.color, lip: Color(p.capLip.uiColor), legend: p.capLegend.color, width: 64)
            cap(Image(systemName: "return"), face: p.accent.color, lip: Color(p.accent.mixed(with: .black, 0.45)),
                legend: p.onAccent.color, width: 64)
                .offset(y: 3)
        }
    }

    private func cap(_ legend: some View, face: Color, lip: Color, legend legendColor: Color, width: CGFloat) -> some View {
        legend
            .font(.custom(Typeface.monoName(.semibold), fixedSize: 20))
            .foregroundStyle(legendColor)
            .frame(width: width, height: 60)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(face)
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .center),
                                      lineWidth: 1))
            )
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(lip).offset(y: 5))
            .padding(.bottom, 5)
    }
}
