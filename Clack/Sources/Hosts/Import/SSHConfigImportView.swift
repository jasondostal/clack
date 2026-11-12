import ClackTransport
import SwiftUI
import UniformTypeIdentifiers

/// Import from SSH config: paste the text of ~/.ssh/config (or pick the file), check
/// what will be created, import. Two steps in one panel: X closes either.
///
/// Nothing is saved until Import, and then all at once (`HostStore.importHosts`); the
/// hosts screen offers Undo import right after.
struct SSHConfigImportView: View {
    var initialText = ""
    /// Start on the preview (a file was opened, or a debug run).
    var startsOnPreview = false
    /// After a successful import: what it did, and how many hosts it created and updated.
    let imported: (HostImportReceipt) -> Void

    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var text = ""
    @State private var step: Step = .text
    @State private var plan = SSHImportPlan()
    @State private var choices = SSHImportChoices()
    @State private var keys: [StoredKeyInfo] = []
    @State private var picking = false
    @State private var useGroup = false
    @State private var groupName = "Imported"
    @State private var showsIgnored = false
    @State private var errorMessage: String?
    @State private var loaded = false
    @FocusState private var focus: Field?

    enum Step { case text, preview }
    enum Field: Hashable { case text, defaultUser, group }

    var body: some View {
        Group {
            switch step {
            case .text: textStep
            case .preview: previewStep
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            openFile(result)
        }
        .alert("Couldn't import", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .task {
            guard !loaded else { return }
            loaded = true
            text = initialText
            keys = (try? await CredentialStore.shared.listKeys()) ?? []
            if startsOnPreview, !text.isEmpty { preview() }
            #if DEBUG
            applyDebugState()
            #endif
        }
    }

    // MARK: Step 1: the text

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var textStep: some View {
        PanelScaffold(title: "Import SSH config", closeLabel: "Cancel", close: { dismiss() }) {
            Button("Preview", action: preview)
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .disabled(trimmed.isEmpty)
                .padding(.trailing, Space.s)
        } content: {
            PanelSection("SSH config") {
                configWell
                HStack(spacing: Space.s) {
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            text = pasted
                            preview()
                        }
                    } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                        .accessibilityLabel("Paste config from clipboard")
                    Button { picking = true } label: { Label("Choose file", systemImage: "folder") }
                        .accessibilityHint("Opens a file from Files")
                    if !text.isEmpty {
                        Button { text = "" } label: { Label("Clear", systemImage: "xmark") }
                    }
                    Spacer(minLength: 0)
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                SectionNote("The text of ~/.ssh/config, or the file itself (from Files, iCloud Drive or a drive). Nothing is saved until you have checked the list and pressed Import.",
                            symbol: "doc.text")
            }
            PanelSection("What comes across") {
                VStack(alignment: .leading, spacing: Space.s) {
                    bullet("Each Host with its HostName, User and Port, with defaults from Host * and wildcard blocks.")
                    bullet("ProxyJump as Connect through, chains included; LocalForward and DynamicForward as port forwards; RemoteCommand as the startup command.")
                    bullet("IdentityFile can't be read from here: it picks the key in Clack with the same name, if there is one.")
                    bullet("Match blocks and Include lines are skipped, and say so.")
                }
            }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text("\u{2022}").foregroundStyle(p.accent.color).accessibilityHidden(true)
            Text(text).foregroundStyle(p.textSecondary.color).fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }

    private var configWell: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(Typeface.mono(12, relativeTo: .footnote))
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .scrollContentBackground(.hidden)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .text)
                .frame(minHeight: 220)
                .accessibilityLabel("SSH config text")
            if text.isEmpty {
                Text(verbatim: "Host bastion\n    HostName bastion.example.net\n    User ops\n\nHost db\n    HostName 192.0.2.40\n    ProxyJump bastion")
                    .font(Typeface.mono(12, relativeTo: .footnote))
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
            .strokeBorder(focus == .text ? p.accent.color : p.stroke.color, lineWidth: focus == .text ? 1.5 : 1))
    }

    private func preview() {
        guard !trimmed.isEmpty else { return }
        focus = nil
        plan = SSHConfigImporter.plan(text, existing: hosts.hosts, keys: keys)
        choices = SSHImportChoices()
        // One key in Clack: it is almost certainly the one these servers know.
        if keys.count == 1, plan.entries.contains(where: { $0.keyID == nil }) { choices.defaultKeyID = keys[0].id }
        withAnimation(Motion.animation(reduceMotion: reduceMotion)) { step = .preview }
    }

    private func openFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= SSHConfigParser.maxBytes else {
                    errorMessage = "That file is over 1 MB: not an SSH config."
                    return
                }
                let data = try Data(contentsOf: url)
                guard let contents = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                      !data.contains(0) else {
                    errorMessage = "That file isn't text."
                    return
                }
                text = contents
                preview()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Step 2: the preview

    private var changes: SSHImportChanges { plan.changes(choices) }
    private var missingUsers: [SSHImportEntry] { plan.missingUsers(choices) }
    private var canImport: Bool { missingUsers.isEmpty && !changes.isEmpty }

    private var previewStep: some View {
        let needed = plan.neededBy(choices)
        let changes = self.changes
        return PanelScaffold(title: "Import hosts", closeLabel: "Cancel", close: { dismiss() }) {
            Button(importTitle(changes), action: performImport)
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .disabled(!canImport)
                .padding(.trailing, Space.s)
        } content: {
            summary(changes)
            if !plan.notes.isEmpty { notesCard }
            if !missingUsers.isEmpty { defaultUserSection }
            if plan.entries.contains(where: { $0.keyID == nil }) { defaultKeySection }
            if !plan.entries.isEmpty {
                PanelSection("Hosts") {
                    LazyVStack(spacing: Space.s) {
                        ForEach(plan.entries) { entry in
                            SSHImportEntryCard(entry: entry, plan: plan, choices: $choices, neededBy: needed[entry.id] ?? [],
                                               defaultKeyName: keys.first { $0.id == choices.defaultKeyID }?.name)
                        }
                    }
                    if plan.omitted > 0 {
                        SectionNote("\(plan.omitted) more hosts in this config aren't listed: an import takes \(SSHConfigImporter.limit) at most.",
                                    symbol: "exclamationmark.circle")
                    }
                }
                optionsSection
            }
            if !plan.ignored.isEmpty { ignoredSection }
        }
    }

    private func importTitle(_ changes: SSHImportChanges) -> String {
        let count = changes.created.count + changes.updated.count
        return count == 0 ? "Import" : "Import \(count)"
    }

    private func summary(_ changes: SSHImportChanges) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(summaryText(changes))
                .font(.subheadline)
                .foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            Button { withAnimation(Motion.animation(reduceMotion: reduceMotion)) { step = .text } } label: {
                Label("Edit text", systemImage: "chevron.left")
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        }
    }

    private func summaryText(_ changes: SSHImportChanges) -> String {
        if plan.tooLarge { return "That text is over 1 MB: not an SSH config Clack can read." }
        if plan.entries.isEmpty {
            return plan.notes.isEmpty
                ? "No hosts in this text. A host is a Host line with a name (wildcard patterns like Host * only give defaults)."
                : "No hosts to import from this text."
        }
        var parts: [String] = []
        parts.append(changes.created.isEmpty ? "Nothing new to add" : "Adds \(Self.count(changes.created.count, "host"))")
        if !changes.updated.isEmpty { parts.append("updates \(Self.count(changes.updated.count, "saved host"))") }
        let skipped = plan.entries.filter { plan.isIncluded($0, choices) && plan.duplicateChoice(for: $0, choices) == .skip }.count
        if skipped > 0 { parts.append("skips \(skipped) already saved") }
        return parts.joined(separator: ", ") + "."
    }

    static func count(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }

    private var notesCard: some View {
        let problems = plan.notes.filter { $0.kind == .problem }
        let skipped = plan.notes.filter { $0.kind == .skipped }
        return VStack(alignment: .leading, spacing: Space.m) {
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Label(problems.count == 1 ? "1 line couldn't be used" : "\(problems.count) lines couldn't be used",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(p.error.color)
                    ForEach(problems, id: \.self) { note in noteLine(note) }
                }
            }
            if !skipped.isEmpty {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Label("Skipped", systemImage: "arrow.uturn.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(p.text.color)
                    ForEach(skipped, id: \.self) { note in noteLine(note) }
                }
            }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(problems.isEmpty ? Color.clear : p.error.color.opacity(0.45), lineWidth: 1))
    }

    private func noteLine(_ note: SSHConfigNote) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text("\(note.line)")
                .font(Typeface.mono(12, .semibold, relativeTo: .footnote))
                .foregroundStyle(p.textTertiary.color)
                .frame(minWidth: 26, alignment: .trailing)
                .accessibilityLabel("Line \(note.line)")
            Text(note.message)
                .font(.footnote)
                .foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var defaultUserSection: some View {
        let names = missingUsers.map(\.name)
        let list = names.count > 4 ? names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" : HostListView.list(names)
        return PanelSection("User") {
            PanelField(label: "User for hosts that don't name one", text: $choices.defaultUser, placeholder: "e.g. ops",
                       mono: true, field: Field.defaultUser, focus: $focus,
                       problem: "\(list) \(names.count == 1 ? "has" : "have") no User in the config. Enter who to sign in as, or switch \(names.count == 1 ? "it" : "them") off.",
                       submit: .done) { focus = nil }
        }
    }

    /// Which key the hosts without one sign in with. A config rarely names a key Clack
    /// has, and servers that only take keys refuse a password host outright.
    private var defaultKeySection: some View {
        let chosen = keys.first { $0.id == choices.defaultKeyID }
        return PanelSection("Sign in") {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Key for hosts that don't name one")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(p.textSecondary.color)
                Menu {
                    Button { choices.defaultKeyID = nil } label: {
                        if chosen == nil { Label("Password, asked when connecting", systemImage: "checkmark") } else { Text("Password, asked when connecting") }
                    }
                    if !keys.isEmpty { Divider() }
                    ForEach(keys) { key in
                        Button { choices.defaultKeyID = key.id } label: {
                            if key.id == chosen?.id { Label(key.menuTitle, systemImage: "checkmark") } else { Text(key.menuTitle) }
                        }
                    }
                    if keys.isEmpty { Text("No keys yet (make one in Keys)") }
                } label: {
                    HStack {
                        Image(systemName: chosen == nil ? "ellipsis.rectangle" : "key.horizontal")
                            .foregroundStyle(chosen == nil ? p.textSecondary.color : p.accent.color)
                        Text(chosen?.name ?? "Password")
                            .font(Typeface.mono(15, relativeTo: .body))
                            .foregroundStyle(p.text.color)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(p.textSecondary.color)
                    }
                    .modifier(FieldWell(focused: false, problem: false))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Key for hosts that don't name one")
                .accessibilityValue(chosen?.name ?? "Password")
            }
            SectionNote(chosen == nil
                        ? "Servers that only accept keys will refuse these hosts until you choose a key here or in each host's editor."
                        : "New hosts without their own key sign in with \(chosen!.name). Change any host later in its editor.",
                        symbol: chosen == nil ? "exclamationmark.circle" : "info.circle")
        }
    }

    private var optionsSection: some View {
        PanelSection("Options") {
            VStack(spacing: 0) {
                SettingToggleRow(title: "Use mosh for these",
                                 detail: "An SSH config can't say. Mosh needs mosh on each server; you can change any host later.",
                                 isOn: $choices.useMosh)
                CardDivider()
                SettingToggleRow(title: "Put them in a group",
                                 detail: "New hosts are listed together under one name.",
                                 isOn: Binding(get: { useGroup }, set: { useGroup = $0; syncGroup() }))
                if useGroup {
                    PanelField(label: "Group name", text: Binding(get: { groupName }, set: { groupName = $0; syncGroup() }),
                               placeholder: "Imported", field: Field.group, focus: $focus,
                               problem: choices.group == nil ? "Enter a name for the group." : nil,
                               hint: hosts.groupNames.contains(choices.group ?? "") ? "They join the group already called \(choices.group!)." : nil,
                               submit: .done) { focus = nil }
                        .padding(.horizontal, Space.l)
                        .padding(.bottom, Space.l)
                }
            }
            .cardBackground()
            SectionNote("Passwords aren't in an SSH config: a host without a matching key asks for one when connecting. Updated hosts keep their name, group and password.",
                        symbol: "info.circle")
        }
    }

    private func syncGroup() {
        choices.group = useGroup ? HostSections.normalized(groupName, existing: hosts.groupNames) : nil
    }

    private var ignoredSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Button { withAnimation(Motion.animation(reduceMotion: reduceMotion)) { showsIgnored.toggle() } } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .rotationEffect(.degrees(showsIgnored ? 90 : 0))
                        .accessibilityHidden(true)
                    Text("Ignored options")
                        .font(.subheadline.weight(.semibold))
                    Text("\(plan.ignored.count)")
                        .font(Typeface.mono(12, .semibold, relativeTo: .footnote))
                        .foregroundStyle(p.textTertiary.color)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(p.textSecondary.color)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressDimStyle())
            .accessibilityLabel("Ignored options, \(plan.ignored.count)")
            .accessibilityValue(showsIgnored ? "Shown" : "Hidden")
            if showsIgnored {
                SectionNote("Clack has no use for these, so they weren't imported. Nothing else was left out.")
                MonoBlock(lines: plan.ignored.map { "\($0.keyword)  " + Self.lines($0.lines) }, selectable: false)
            }
        }
    }

    /// "line 3", "lines 3, 9 and 14".
    static func lines(_ numbers: [Int]) -> String {
        let shown = numbers.prefix(6).map(String.init)
        let more = numbers.count > 6 ? " and \(numbers.count - 6) more" : ""
        return (numbers.count == 1 ? "line " : "lines ") + shown.joined(separator: ", ") + more
    }

    private func performImport() {
        guard canImport else {
            Haptics.warning()
            if !missingUsers.isEmpty { focus = .defaultUser }
            return
        }
        let changes = self.changes
        do {
            let receipt = try hosts.importHosts(created: changes.created, updated: changes.updated)
            Haptics.key()
            imported(receipt)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    #if DEBUG
    /// -debugImport sample|preview|user|group (see `SSHConfigImportView.debugSample`).
    private func applyDebugState() {
        guard let mode = LaunchOptions.importConfig else { return }
        if mode != "empty", !LaunchOptions.isFlag(mode), text.isEmpty {
            text = mode == "user" ? Self.debugSample + "\nHost backup\n    HostName backup.example.net\n" : Self.debugSample
        }
        if ["preview", "user", "group", "ignored"].contains(mode) { preview() }
        if mode == "group" {
            useGroup = true
            syncGroup()
            choices.useMosh = false
        }
        if mode == "ignored" { showsIgnored = true }
    }
    #endif

    #if DEBUG
    /// The example config for screenshots, debug runs and tests (debug builds only):
    /// invented names, documentation addresses (RFC 5737), and a host the sample hosts
    /// already have (nas).
    static let debugSample = """
    # Work
    Include ~/.ssh/config.d/*

    Host bastion
        HostName bastion.example.net
        User ops
        IdentityFile ~/.ssh/laptop_ed25519

    Host db
        HostName 192.0.2.40
        User postgres
        ProxyJump bastion
        LocalForward 5432 localhost:5432

    Host web1 web2
        HostName %h.example.net
        User deploy
        ProxyJump bastion
        ForwardAgent yes

    Host nas
        HostName nas.local
        Port 2222
        User admin
        DynamicForward 1080

    Match exec "test -f ~/.vpn"
        ProxyJump bastion

    Host *
        ServerAliveInterval 30
        AddKeysToAgent yes
        Compression yes
    """
    #endif
}

/// One host on the preview: switch, name, address, route, forwards, sign-in, and for a
/// duplicate the choice of what to do with it.
private struct SSHImportEntryCard: View {
    let entry: SSHImportEntry
    let plan: SSHImportPlan
    @Binding var choices: SSHImportChoices
    /// Included hosts that go through this one (it can't be switched off while they do).
    let neededBy: [UUID]
    /// The key chosen for hosts whose config names none Clack has; nil = password.
    var defaultKeyName: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    private var included: Bool { !choices.excluded.contains(entry.id) || !neededBy.isEmpty }
    private var locked: Bool { !neededBy.isEmpty }
    private var duplicate: HostProfile? { plan.duplicate(of: entry, choices) }
    private var duplicateChoice: SSHImportDuplicateChoice { plan.duplicateChoice(for: entry, choices) ?? .skip }
    private var user: String? { plan.user(for: entry, choices) }

    private var endpoint: String {
        let address = HostKeyTrust.endpoint(hostname: entry.hostname, port: entry.port)
        return user.map { "\($0)@" + address } ?? address
    }

    private var jumpName: String? {
        guard let upstream = entry.upstream, let hop = plan.entry(upstream) else { return nil }
        if let saved = plan.duplicate(of: hop, choices), plan.duplicateChoice(for: hop, choices) != .addAnyway {
            return saved.displayName
        }
        return hop.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) { header }
                .buttonStyle(PressDimStyle())
                .disabled(locked)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
                .accessibilityValue(included ? "Included" : "Not included")
                .accessibilityHint(locked ? "Needed as a jump host" : "Switches it on or off")
                .accessibilityAddTraits(.isButton)
            if included {
                details
                    .padding(.horizontal, Space.l)
                    .padding(.bottom, Space.m)
            }
        }
        .cardBackground()
        .opacity(included ? 1 : 0.6)
    }

    private func toggle() {
        guard !locked else { return }
        Haptics.key()
        if choices.excluded.contains(entry.id) { choices.excluded.remove(entry.id) } else { choices.excluded.insert(entry.id) }
    }

    private var accessibilityText: String {
        var parts = [entry.name, endpoint]
        if let jumpName { parts.append("via " + jumpName) }
        if let duplicate { parts.append("already saved as " + duplicate.displayName) }
        return parts.joined(separator: ", ")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: included ? (locked ? "lock.circle.fill" : "checkmark.circle.fill") : "circle")
                .font(.title3)
                .foregroundStyle(included ? p.accent.color : p.stroke.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(entry.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                        .lineLimit(2)
                    if !typeSize.isAccessibilitySize {
                        CarrierBadge(choices.useMosh && (duplicate == nil || duplicateChoice == .addAnyway) ? .mosh : (duplicate?.carrier ?? .ssh))
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    }
                    Spacer(minLength: 0)
                }
                Text(endpoint)
                    .font(Typeface.mono(13, relativeTo: .footnote))
                    .foregroundStyle(user == nil ? p.error.color : p.textSecondary.color)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    .truncationMode(.middle)
                if !entry.otherAliases.isEmpty {
                    Text("Also " + entry.otherAliases.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(p.textTertiary.color)
                }
                if !entry.isDefined {
                    Text("Only named in ProxyJump: added with its address alone")
                        .font(.footnote)
                        .foregroundStyle(p.textTertiary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let jumpName {
                detail("arrow.triangle.turn.up.right.diamond", "via " + jumpName)
            }
            ForEach(entry.forwards) { rule in
                HStack(spacing: Space.s) {
                    CarrierBadge(label: rule.kind == .dynamic ? "-D" : "-L")
                    Text(rule.summary)
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            if let command = entry.startupCommand {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("$").foregroundStyle(p.accent.color)
                    Text(command).foregroundStyle(p.textSecondary.color).lineLimit(1).truncationMode(.tail)
                }
                .font(Typeface.mono(13, relativeTo: .footnote))
            }
            credentialLine
            if locked {
                detail("lock", "Needed as the jump host for " + HostListView.list(neededBy.compactMap { plan.entry($0)?.name }))
            }
            ForEach(entry.notes, id: \.self) { note in
                detail("info.circle", note, tertiary: true)
            }
            if let duplicate { duplicateRow(duplicate) }
        }
        .padding(.leading, 34)
    }

    private var credentialLine: some View {
        switch entry.credential {
        case .password:
            if let defaultKeyName, duplicateChoice != .update { return detail("key.horizontal", "Key: " + defaultKeyName) }
            return detail("ellipsis.rectangle", "Password, asked when connecting")
        case .key(let name):
            return detail("key.horizontal", "Key: " + name)
        case .keyNotFound(let file):
            if let defaultKeyName, duplicateChoice != .update {
                return detail("key.horizontal", "Key: \(defaultKeyName) (\(file) isn't in Clack)")
            }
            return detail("key.horizontal", "Choose a key in the editor: \(file) isn't in Clack", warning: true)
        }
    }

    private func detail(_ symbol: String, _ text: String, warning: Bool = false, tertiary: Bool = false) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).imageScale(.small)
        }
        .labelStyle(TightLabelStyle())
        .font(.footnote)
        .foregroundStyle(warning ? p.stalled.color : tertiary ? p.textTertiary.color : p.textSecondary.color)
    }

    private func duplicateRow(_ saved: HostProfile) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Label("Already saved as \(saved.displayName)", systemImage: "square.on.square")
                .labelStyle(TightLabelStyle())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(p.text.color)
            DuplicateChoiceChips(selection: Binding(
                get: { duplicateChoice },
                set: { choices.duplicates[entry.id] = $0 }))
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.top, Space.xs)
    }
}

/// Skip / Update / Add anyway, as three small keycaps with the chosen one lit.
private struct DuplicateChoiceChips: View {
    @Binding var selection: SSHImportDuplicateChoice
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    private func title(_ choice: SSHImportDuplicateChoice) -> String {
        switch choice {
        case .skip: return "Skip"
        case .update: return "Update"
        case .addAnyway: return "Add anyway"
        }
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
                                                  : AnyLayout(HStackLayout(spacing: Space.xs))
        layout {
            ForEach(SSHImportDuplicateChoice.allCases, id: \.self) { choice in
                let chosen = choice == selection
                Button {
                    if !chosen { Haptics.key() }
                    selection = choice
                } label: {
                    Text(title(choice))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(chosen ? p.onAccent.color : p.text.color)
                        .padding(.horizontal, Space.m)
                        .frame(minHeight: 32)
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                        .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                            .fill(chosen ? p.accent.color : p.raised.color))
                        .overlay(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                            .strokeBorder(chosen ? Color.clear : p.stroke.color, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressDimStyle())
                .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
            }
        }
    }
}
