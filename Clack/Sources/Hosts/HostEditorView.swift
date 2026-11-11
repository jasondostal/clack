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
    @State private var hasSavedPassword = false
    @State private var startupCommand = ""
    @State private var carrier: Carrier = .ssh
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
    /// "Split into user deploy and port 2222", after a user@host:port went into Hostname.
    @State private var splitNote: String?

    enum Field: String, Hashable, CaseIterable {
        case hostname, username, port, name, password, command
    }

    /// Next field for the return key, in screen order.
    private func next(after field: Field) -> Field? {
        let order: [Field] = usesKey ? [.hostname, .username, .port, .name, .command]
                                     : [.hostname, .username, .port, .name, .password, .command]
        guard let index = order.firstIndex(of: field), index + 1 < order.count else { return nil }
        return order[index + 1]
    }

    private struct Snapshot: Equatable {
        var name, hostname, port, username, password, command: String
        var usesKey: Bool
        var keyID: UUID?
        var carrier: Carrier
    }

    private var snapshot: Snapshot {
        Snapshot(name: name, hostname: hostname, port: port, username: username, password: password,
                 command: startupCommand, usesKey: usesKey, keyID: keyID, carrier: carrier)
    }

    private var hasChanges: Bool { initial != nil && initial != snapshot }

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
            PanelHeader(title: title, closeLabel: "Cancel", close: { dismiss() }) {
                Button("Save") { Task { await attemptSave() } }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .disabled(saving)
                    .padding(.trailing, Space.s)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xxl) {
                        addressSection
                        carrierSection
                        authSection
                        commandSection
                    }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.m)
                    .padding(.bottom, Space.xxl)
                }
                .scrollDismissesKeyboard(.interactively)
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
        .interactiveDismissDisabled(hasChanges)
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
            SectionLabel("Address")
            PanelField(label: "Hostname", text: $hostname, placeholder: "server.example.net",
                        mono: true, keyboard: .URL, field: .hostname, focus: $focus,
                        problem: shownProblem(.hostname),
                        note: splitNote, submit: submitLabel(.hostname)) { advance(from: .hostname) }
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(alignment: .top, spacing: Space.m) {
                    PanelField(label: "Username", text: $username, placeholder: "root", mono: true,
                                field: .username, focus: $focus, problem: shownProblem(.username),
                                showsMessages: false,
                                submit: submitLabel(.username)) { advance(from: .username) }
                    PanelField(label: "Port", text: $port, placeholder: "22", mono: true,
                                keyboard: .numbersAndPunctuation, field: .port, focus: $focus,
                                problem: shownProblem(.port), showsMessages: false,
                                submit: submitLabel(.port)) { advance(from: .port) }
                        .frame(width: 104)
                }
                // The narrow port column can't hold a sentence: the row's problems go under it.
                ForEach([Field.username, .port], id: \.self) { field in
                    if let problem = shownProblem(field) { FieldProblem(text: problem).transition(.opacity) }
                }
            }
            PanelField(label: "Name", text: $name,
                        placeholder: hostname.isEmpty ? "Optional" : hostname.trimmingCharacters(in: .whitespaces),
                        field: .name, focus: $focus, hint: "Shown on the host's card. The hostname if empty.",
                        submit: submitLabel(.name)) { advance(from: .name) }
        }
    }

    private var carrierSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Connect with")
            ChoiceTiles(options: [
                .init(value: Carrier.ssh, title: "SSH", detail: "Works with any SSH server. Drops when the network changes.",
                      symbol: "point.3.connected.trianglepath.dotted"),
                .init(value: Carrier.mosh, title: "Mosh", detail: "Survives sleep and network changes. Needs mosh on the server.",
                      symbol: "antenna.radiowaves.left.and.right"),
            ], selection: $carrier)
        }
    }

    private var authSection: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel("Sign in with")
            ChoiceTiles(options: [
                .init(value: false, title: "Password", detail: "Saved on this device, or asked for each time.",
                      symbol: "ellipsis.rectangle"),
                .init(value: true, title: "Key", detail: "A key made on this iPhone or imported into Clack.",
                      symbol: "key.horizontal"),
            ], selection: $usesKey)
            if usesKey {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Key")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(p.textSecondary.color)
                    HStack(spacing: Space.s) {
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
                            placeholder: hasSavedPassword ? "Saved (type to replace)" : "Optional",
                            secure: true, field: .password, focus: $focus,
                            hint: (keysSync ? "Stored in iCloud Keychain." : "Stored in the Keychain on this device only.")
                                + " Leave empty to be asked each time.",
                            submit: submitLabel(.password)) { advance(from: .password) }
            }
        }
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
        splitHostname(includePort: true)
        let ordered = Field.allCases.filter { problems[$0] != nil }
        guard ordered.isEmpty, keyProblem == nil else {
            withAnimation(Motion.animation(reduceMotion: reduceMotion)) { triedSave = true }
            Haptics.warning()
            focus = ordered.first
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
            switch source.auth {
            case .password: usesKey = false
            case .key(let id): usesKey = true; keyID = id
            }
        }
        if let original {
            hasSavedPassword = (try? await CredentialStore.shared.password(hostID: original.id)) != nil
        }
        keys = (try? await CredentialStore.shared.listKeys()) ?? []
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
        do {
            if usesKey {
                try await CredentialStore.shared.deletePassword(hostID: host.id)
            } else if !password.isEmpty {
                try await CredentialStore.shared.setPassword(password, hostID: host.id)
            }
            try hosts.save(host)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
