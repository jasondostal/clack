import ClackTransport
import SwiftUI

/// Add or edit a host. Secrets go to the Keychain, the rest to the host store.
///
/// A panel in the app's own style: X closes, Save saves. Problems show under their
/// field once you've left it or pressed Save (Save then jumps to the first one).
/// `user@host:port` typed or pasted into Hostname is split into its fields.
struct HostEditorView: View {
    let original: HostProfile?
    /// Prefills a new host (saving a quick-connect session). Ignored when editing.
    var template: HostProfile? = nil

    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p

    @State private var name = ""
    @State private var hostname = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var usesKey = false
    @State private var keyID: UUID?
    @State private var password = ""
    @State private var forgetPassword = false
    @State private var moreOptions = false
    @State private var confirmDiscard = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hasSavedPassword = false
    @State private var startupCommand = ""
    @State private var carrier: Carrier = .ssh
    @State private var jumpHostID: UUID?
    @State private var forwards: [PortForward] = []
    @State private var group: String?
    @State private var editingForward: ForwardEdit?
    @State private var showingLiveForwards = false
    @State private var agentForwarding: AgentForwarding = .off
    @ObservedObject private var forwardsRegistry = ForwardsRegistry.shared
    @State private var keys: [StoredKeyInfo] = []
    @State private var importingKey = false
    @AppStorage(CredentialStore.synchronizesKey) private var keysSync = false
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var loaded = false
    @State private var initial: Snapshot?

    @FocusState private var focus: Field?
    /// Fields left at least once: their problems may show.
    @State private var visited: Set<Field> = []
    @State private var triedSave = false
    @State private var invalidKeyAttempts = 0
    /// "Split into user deploy and port 2222", after a user@host:port went into Hostname.
    @State private var splitNote: String?

    enum Field: String, Hashable, CaseIterable {
        case hostname, username, port, name, password, command
    }

    /// Next field for the return key, in screen order.
    private func next(after field: Field) -> Field? {
        let order: [Field] = usesKey ? [.hostname, .username, .port, .name, .command]
                                     : [.hostname, .username, .port, .name, .password, .command]
        let fields = moreOptions ? order : order.filter { $0 != .command }
        guard let index = fields.firstIndex(of: field), index + 1 < fields.count else { return nil }
        return fields[index + 1]
    }

    private struct Snapshot: Equatable {
        var name, hostname, port, username, password, command: String
        var usesKey: Bool
        var keyID: UUID?
        var carrier: Carrier
        var jumpHostID: UUID?
        var forwards: [PortForward]
        var group: String?
        var agentForwarding: AgentForwarding = .off
    }

    private var snapshot: Snapshot {
        var snapshot = Snapshot(name: name, hostname: hostname, port: port, username: username, password: password,
                                command: startupCommand, usesKey: usesKey, keyID: keyID, carrier: carrier,
                                jumpHostID: jumpHostID, forwards: forwards, group: group)
        snapshot.agentForwarding = agentForwarding
        return snapshot
    }

    /// A forward being added (nil rule) or edited, for the rule editor sheet.
    private struct ForwardEdit: Identifiable {
        let id = UUID()
        var rule: PortForward?
    }

    /// The host as edited so far, for the jump host choices (its id is the saved one).
    private var editedSelf: HostProfile {
        var host = original ?? template ?? HostProfile(id: Self.newHostID, name: "", hostname: "", username: "", auth: .password)
        host.jumpHostID = jumpHostID
        return host
    }

    /// Stands in for a host not saved yet: nothing refers to it.
    private static let newHostID = UUID()

    private var hasChanges: Bool { initial != nil && (initial != snapshot || forgetPassword) }

    private var problems: [Field: String] {
        var found: [Field: String] = [:]
        found[.hostname] = HostAddressInput.hostnameProblem(hostname)
        found[.port] = HostAddressInput.portProblem(port)
        found[.username] = HostAddressInput.usernameProblem(username)
        return found
    }

    private var keyProblem: String? {
        usesKey && keyID == nil ? "Choose a key, or import one." : nil
    }

    private func shownProblem(_ field: Field) -> String? {
        guard triedSave || visited.contains(field) else { return nil }
        return problems[field]
    }

    private var title: String { original != nil ? "Edit host" : template != nil ? "Save host" : "New host" }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: title, closeLabel: "Cancel", close: {
                if hasChanges { confirmDiscard = true } else { dismiss() }
            }) {
                Button("Save") { Task { await attemptSave() } }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .disabled(saving || !loaded)
                    .padding(.trailing, Space.s)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xl) {
                        addressSection
                        carrierSection
                        authSection.id("signIn")
                        DisclosureGroup(isExpanded: $moreOptions) {
                            VStack(alignment: .leading, spacing: Space.xl) {
                                HostGroupPicker(group: $group, groups: hosts.groupNames).id(EditorSection.group)
                                commandSection
                                routeSection.id(EditorSection.route)
                                forwardsSection.id(EditorSection.forwards)
                                AgentForwardingSection(setting: $agentForwarding, carrier: carrier,
                                                       signInKeyID: usesKey ? keyID : nil, keys: keys).id(EditorSection.agent)
                            }
                            .padding(.top, Space.m)
                        } label: {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Label("More options", systemImage: "slider.horizontal.3")
                                    .font(.body.weight(.semibold)).foregroundStyle(p.text.color)
                                Text("Group, startup command, jump host and forwarding")
                                    .font(.footnote).foregroundStyle(p.textSecondary.color)
                            }
                            .padding(.vertical, Space.s)
                        }
                        .tint(p.accent.color)
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.m)
                    .padding(.bottom, Space.xxl)
                }
                .scrollDismissesKeyboard(.interactively)
                #if DEBUG
                .task {
                    guard let name = LaunchOptions.editorScroll, let section = EditorSection(rawValue: name) else { return }
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    proxy.scrollTo(section, anchor: .top)
                }
                #endif
                .onChange(of: invalidKeyAttempts) { _, _ in
                    proxy.scrollTo("signIn", anchor: .top)
                }
                .onChange(of: focus) { old, new in
                    if let old {
                        visited.insert(old)
                        if old == .hostname { splitHostname(includePort: true) }
                    }
                    if let new {
                        withAnimation(Motion.animation(reduceMotion: reduceMotion)) {
                            proxy.scrollTo(new, anchor: .center)
                        }
                    }
                }
            }
        }
        .canvasBackground()
        .disabled(saving)
        .interactiveDismissDisabled(hasChanges || saving)
        .alert("Discard your changes?", isPresented: $confirmDiscard) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(item: $editingForward) { edit in
            ForwardRuleEditorView(
                original: edit.rule,
                others: forwards.filter { $0.id != edit.rule?.id },
                save: { rule in
                    if let index = forwards.firstIndex(where: { $0.id == rule.id }) {
                        forwards[index] = rule
                    } else {
                        forwards.append(rule)
                    }
                },
                delete: edit.rule.map { rule in { forwards.removeAll { $0.id == rule.id } } })
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        .sheet(isPresented: $showingLiveForwards) {
            ForwardsPanelView(host: editedSelf.with(forwards: forwards))
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        .sheet(isPresented: $importingKey) {
            KeyImportView(initialText: "") { imported in
                keys.append(imported)
                keys.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                keyID = imported.id
            }
        }
        .alert("Couldn't save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .task { await load() }
        .onChange(of: hostname) { old, new in
            // A paste (more than one character at once) may carry a port too; while
            // typing, only `@` is unambiguous.
            splitHostname(includePort: new.count - old.count > 1)
        }
    }

    // MARK: Sections

    private var addressSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            PanelField(label: "Hostname", text: $hostname, placeholder: "server.example.net",
                        mono: true, keyboard: .URL, field: .hostname, focus: $focus,
                        problem: shownProblem(.hostname),
                        note: splitNote, submit: submitLabel(.hostname)) { advance(from: .hostname) }
            VStack(alignment: .leading, spacing: Space.s) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.m))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: Space.m))
                layout {
                    PanelField(label: "Username", text: $username, placeholder: "root", mono: true,
                                field: .username, focus: $focus, problem: shownProblem(.username),
                                showsMessages: false,
                                submit: submitLabel(.username)) { advance(from: .username) }
                    PanelField(label: "Port", text: $port, placeholder: "22", mono: true,
                                keyboard: .numbersAndPunctuation, field: .port, focus: $focus,
                                problem: shownProblem(.port), showsMessages: false,
                                submit: submitLabel(.port)) { advance(from: .port) }
                        .frame(width: typeSize.isAccessibilitySize ? nil : 104)
                }
                // The narrow port column can't hold a sentence: the row's problems go under it.
                ForEach([Field.username, .port], id: \.self) { field in
                    if let problem = shownProblem(field) { FieldProblem(text: problem).transition(.opacity) }
                }
            }
            PanelField(label: "Name", text: $name,
                        placeholder: hostname.isEmpty ? "Optional" : hostname.trimmingCharacters(in: .whitespaces),
                        field: .name, focus: $focus, hint: nil,
                        submit: submitLabel(.name)) { advance(from: .name) }
        }
    }

    private var carrierSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Connect with")
            ConnectionChoice(options: [
                .init(value: Carrier.ssh, title: "SSH", detail: "Standard SSH. Reconnect if your network changes.",
                      symbol: "point.3.connected.trianglepath.dotted"),
                .init(value: Carrier.mosh, title: "Mosh", detail: "Roam between networks. Requires mosh-server.",
                      symbol: "antenna.radiowaves.left.and.right"),
            ], selection: $carrier)
        }
    }

    enum EditorSection: String, Hashable {
        case route, forwards, group
        case agent
    }

    private var jumpChoices: [HostProfile] {
        JumpRoute.candidates(for: editedSelf, among: hosts.hosts)
    }

    private var jumpHostName: String {
        guard let jumpHostID else { return "None (direct)" }
        return hosts.host(id: jumpHostID)?.displayName ?? "Missing host"
    }

    /// "Connect through": another saved host as the jump host (ProxyJump).
    private var routeSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Connect through")
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Jump host")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(p.textSecondary.color)
                Menu {
                    Button { jumpHostID = nil } label: {
                        if jumpHostID == nil { Label("None (direct)", systemImage: "checkmark") } else { Text("None (direct)") }
                    }
                    if !jumpChoices.isEmpty { Divider() }
                    ForEach(jumpChoices) { candidate in
                        Button { jumpHostID = candidate.id } label: {
                            let title = candidate.displayName + "  " + HostKeyTrust.endpoint(
                                hostname: candidate.hostname, port: candidate.port, username: candidate.username)
                            if candidate.id == jumpHostID { Label(title, systemImage: "checkmark") } else { Text(title) }
                        }
                    }
                    if jumpChoices.isEmpty { Text("No other saved hosts can be one") }
                } label: {
                    HStack {
                        Image(systemName: "arrow.triangle.turn.up.right.diamond")
                            .foregroundStyle(jumpHostID == nil ? p.textSecondary.color : p.accent.color)
                        Text(jumpHostName)
                            .font(Typeface.mono(15, relativeTo: .body))
                            .foregroundStyle(jumpHostID == nil ? p.textTertiary.color : p.text.color)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(p.textSecondary.color)
                    }
                    .modifier(FieldWell(focused: false, problem: jumpHostID != nil && hosts.host(id: jumpHostID!) == nil))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Jump host: " + jumpHostName)
                Text(routeHint)
                    .font(.footnote)
                    .foregroundStyle(jumpHostID != nil && hosts.host(id: jumpHostID!) == nil ? p.error.color : p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var routeHint: String {
        guard let jumpHostID else {
            return "Connect straight to this host. Or pick a saved host to sign in to first and reach this one from there (like ssh -J)."
        }
        guard let jump = hosts.host(id: jumpHostID) else {
            return "The jump host isn't on this device (deleted, or not synced yet). Pick another, or None."
        }
        if carrier == .mosh {
            return "Only mosh's start (over SSH) goes through \(jump.displayName). Mosh's UDP goes straight from this device to the host, so it must be reachable directly; if not, connect with SSH."
        }
        return "Clack signs in to \(jump.displayName) first, with its own key or password, then reaches this host from there. Files go the same way."
    }

    /// "Port forwards": the rules, add, edit, delete.
    private var forwardsSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline) {
                SectionLabel("Port forwards")
                Spacer(minLength: Space.s)
                if original.map({ forwardsRegistry.session(for: $0.id) != nil }) == true {
                    Button { showingLiveForwards = true } label: {
                        Label("Live status", systemImage: "dot.radiowaves.left.and.right")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(PressDimStyle())
                    .foregroundStyle(p.accent.color)
                }
            }
            if forwards.isEmpty {
                Text("None. A forward makes a port on this device reach a port the server can (ssh -L), or runs a SOCKS proxy through it (ssh -D).")
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(forwards.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 { CardDivider() }
                        forwardRow(rule)
                    }
                }
                .cardBackground()
            }
            if forwards.count < ForwardRuleInput.maxRules {
                Button { editingForward = ForwardEdit(rule: nil) } label: {
                    Label("Add forward", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
            }
            if !forwards.isEmpty || carrier == .mosh {
                SectionNote(carrier == .mosh ? ForwardsWording.notOverMosh : ForwardsWording.foregroundOnly,
                            symbol: carrier == .mosh ? "exclamationmark.circle" : "iphone")
            }
        }
    }

    private func forwardRow(_ rule: PortForward) -> some View {
        Button { editingForward = ForwardEdit(rule: rule) } label: {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(rule.label ?? (rule.kind == .dynamic ? "SOCKS proxy" : "Forward"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(p.text.color)
                        .lineLimit(1)
                    Text(rule.summary)
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Space.s)
                CarrierBadge(label: rule.kind == .dynamic ? "-D" : "-L")
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(p.textTertiary.color)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel((rule.label.map { $0 + ", " } ?? "") + rule.summary)
        .accessibilityHint("Edits this forward")
        .accessibilityAction(named: "Delete") { forwards.removeAll { $0.id == rule.id } }
    }

    private var authSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Sign in with")
            ConnectionChoice(options: [
                .init(value: false, title: "Password", detail: "",
                      symbol: "ellipsis.rectangle"),
                .init(value: true, title: "Key", detail: "",
                      symbol: "key.horizontal"),
            ], selection: $usesKey)
            if usesKey {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Key")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(p.textSecondary.color)
                    AdaptiveStack(spacing: Space.s) {
                        Menu {
                            ForEach(keys) { key in
                                Button { keyID = key.id } label: {
                                    if key.id == keyID { Label(key.menuTitle, systemImage: "checkmark") } else { Text(key.menuTitle) }
                                }
                            }
                            if keys.isEmpty { Text("No keys yet (make one in Keys)") }
                        } label: {
                            HStack {
                                Image(systemName: "key.horizontal")
                                    .foregroundStyle(p.textSecondary.color)
                                Text(keys.first { $0.id == keyID }?.name
                                     ?? (keyID != nil && loaded ? "Key missing on this iPhone" : "Choose a key"))
                                    .font(Typeface.mono(15, relativeTo: .body))
                                    .foregroundStyle(keyID == nil ? p.textTertiary.color : p.text.color)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(p.textSecondary.color)
                            }
                            .modifier(FieldWell(focused: false, problem: triedSave && keyProblem != nil))
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Key: " + (keys.first { $0.id == keyID }?.name ?? "none chosen"))
                        Button { importingKey = true } label: { Label("Import", systemImage: "square.and.arrow.down") }
                            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    }
                    if triedSave, let keyProblem { FieldProblem(text: keyProblem) }
                    Text(keyID != nil && loaded && !keys.contains { $0.id == keyID }
                         ? "This host's key isn't on this iPhone: imported on another device, or deleted. Turn on Sync keys and passwords in Settings on both devices to bring it here, or pick another."
                         : keys.first(where: { $0.id == keyID })?.kind.isDeviceBound == true
                         ? "This key is in this iPhone's Secure Enclave, so this host can sign in with it from this iPhone only."
                         : keysSync ? "Keys are stored in iCloud Keychain and sync to your devices."
                                    : "Keys are stored in the Keychain on this device only.")
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                }
            } else {
                PanelField(label: "Password", text: $password,
                            placeholder: hasSavedPassword && !forgetPassword ? "Saved (type to replace)" : "Optional",
                            secure: true, field: .password, focus: $focus,
                            hint: passwordHint,
                            submit: submitLabel(.password)) { advance(from: .password) }
                if hasSavedPassword && password.isEmpty {
                    Button {
                        forgetPassword.toggle()
                    } label: {
                        Label(forgetPassword ? "Keep saved password" : "Forget saved password",
                              systemImage: forgetPassword ? "arrow.uturn.backward" : "trash")
                            .foregroundStyle(forgetPassword ? p.accent.color : p.error.color)
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var passwordHint: String {
        if !password.isEmpty { return keysSync ? "Save in iCloud Keychain." : "Save in Keychain on this device." }
        guard hasSavedPassword else { return "Leave blank to enter it each time." }
        if forgetPassword {
            return keysSync ? "Saving removes this password from iCloud Keychain on all synced devices."
                            : "Saving removes this password. Clack will ask each time."
        }
        return "Leave blank to keep the saved password."
    }

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("On connect")
            PanelField(label: "Startup command", text: $startupCommand, placeholder: "tmux new -A -s main",
                        mono: true, field: .command, focus: $focus,
                        hint: "Runs instead of the login shell. Leave empty for a shell.",
                        submit: .done) { focus = nil }
        }
    }

    // MARK: Behaviour

    private func submitLabel(_ field: Field) -> SubmitLabel { next(after: field) == nil ? .done : .next }

    private func advance(from field: Field) {
        focus = next(after: field)
    }

    private func splitHostname(includePort: Bool) {
        guard let split = HostAddressInput.split(hostname, includePort: includePort) else { return }
        var moved: [String] = []
        if let user = split.username, !user.isEmpty {
            username = user
            moved.append("user \(user)")
        }
        if let value = split.port {
            port = String(value)
            moved.append("port \(value)")
        }
        hostname = split.hostname
        if !moved.isEmpty {
            withAnimation(Motion.animation(reduceMotion: reduceMotion)) {
                splitNote = "Split out " + moved.joined(separator: " and ") + "."
            }
        }
    }

    private func attemptSave() async {
        guard loaded, !saving else { return }
        splitHostname(includePort: true)
        let ordered = Field.allCases.filter { problems[$0] != nil }
        guard ordered.isEmpty, keyProblem == nil else {
            withAnimation(Motion.animation(reduceMotion: reduceMotion)) { triedSave = true }
            Haptics.warning()
            focus = ordered.first
            if ordered.isEmpty { invalidKeyAttempts += 1 }
            return
        }
        await save()
    }

    private func load() async {
        guard !loaded else { return }
        if let source = original ?? template {
            name = source.name
            hostname = source.hostname
            port = String(source.port)
            username = source.username
            startupCommand = source.startupCommand ?? ""
            carrier = source.carrier
            jumpHostID = source.jumpHostID
            forwards = source.forwards
            group = source.group
            agentForwarding = source.agentForwarding
            switch source.auth {
            case .password: usesKey = false
            case .key(let id): usesKey = true; keyID = id
            }
        }
        if let original {
            do {
                hasSavedPassword = try await CredentialStore.shared.password(hostID: original.id) != nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        keys = (try? await CredentialStore.shared.listKeys()) ?? []
        moreOptions = group != nil || !startupCommand.isEmpty || jumpHostID != nil || !forwards.isEmpty || agentForwarding.isEnabled
        #if DEBUG
        if LaunchOptions.editorScroll != nil || LaunchOptions.editorFocus == "command" { moreOptions = true }
        #endif
        initial = snapshot
        loaded = true
        #if DEBUG
        await applyDebugState()
        #endif
    }

    #if DEBUG
    /// -debugEditorFill, -debugEditorFocus, -debugEditorSave (screenshots).
    private func applyDebugState() async {
        if let fill = LaunchOptions.editorFill {
            hostname = fill.replacingOccurrences(of: "\\n", with: "\n")
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        if LaunchOptions.editorSave { await attemptSave() }
        if let name = LaunchOptions.editorFocus, let field = Field(rawValue: name) {
            focus = field
        }
    }
    #endif

    private func save() async {
        guard let portNumber = HostAddressInput.port(port) else { return }
        saving = true
        defer { saving = false }
        let trimmedHost = hostname.trimmingCharacters(in: .whitespaces)
        let command = startupCommand.trimmingCharacters(in: .whitespaces)
        var host = original ?? template ?? HostProfile(name: "", hostname: "", username: "", auth: .password)
        host.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmedHost : name.trimmingCharacters(in: .whitespaces)
        host.hostname = trimmedHost
        host.port = portNumber
        host.username = username.trimmingCharacters(in: .whitespaces)
        host.auth = usesKey ? .key(id: keyID!) : .password
        host.startupCommand = command.isEmpty ? nil : command
        host.carrier = carrier
        // A jump host that went missing is kept (connecting says so) until changed here.
        host.jumpHostID = jumpHostID == host.id ? nil : jumpHostID
        host.forwards = forwards
        host.group = group
        host.agentForwarding = agentForwarding
        do {
            try await hosts.save(host, password: password, forget: forgetPassword)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension HostStore {
    /// Keep the keychain and the saved profile together if the profile write fails.
    func save(_ host: HostProfile, password: String, forget: Bool,
              credentials: CredentialStore = .shared) async throws {
        let remove = host.auth != .password || (forget && password.isEmpty)
        guard remove || !password.isEmpty else { return try save(host) }
        let previous = try await credentials.password(hostID: host.id)
        if remove {
            if previous != nil { try await credentials.deletePassword(hostID: host.id) }
        } else {
            try await credentials.setPassword(password, hostID: host.id)
        }
        do {
            try save(host)
        } catch {
            if let previous {
                try await credentials.setPassword(previous, hostID: host.id)
            } else if !remove {
                try await credentials.deletePassword(hostID: host.id)
            }
            throw error
        }
    }
}
