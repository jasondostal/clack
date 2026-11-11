import ClackTransport
import SwiftUI

/// Add or edit a host. Secrets go to the Keychain, the rest to the host store.
struct HostEditorView: View {
    let original: HostProfile?
    /// Prefills a new host (saving a quick-connect session). Ignored when editing.
    var template: HostProfile? = nil

    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss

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
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var loaded = false

    private var portNumber: Int? {
        guard let value = Int(port.trimmingCharacters(in: .whitespaces)), (1...65535).contains(value) else { return nil }
        return value
    }

    private var problem: String? {
        if hostname.trimmingCharacters(in: .whitespaces).isEmpty { return "Hostname is required." }
        if portNumber == nil { return "Port must be 1 to 65535." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Username is required." }
        if usesKey && keyID == nil { return "Pick or import a private key." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field("Name", text: $name, prompt: hostname.isEmpty ? "optional" : hostname)
                    field("Hostname", text: $hostname, prompt: "server.example.net", keyboard: .URL)
                    field("Port", text: $port, prompt: "22", keyboard: .numberPad)
                    field("Username", text: $username, prompt: "user")
                }

                Section {
                    CarrierPicker(carrier: $carrier)
                } header: {
                    Text("Connection")
                } footer: {
                    Text(CarrierPicker.note)
                }

                Section {
                    Picker("Authentication", selection: $usesKey) {
                        Text("Password").tag(false)
                        Text("Private key").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if usesKey {
                        Picker("Key", selection: $keyID) {
                            Text("None").tag(UUID?.none)
                            ForEach(keys) { key in Text(key.name).tag(UUID?.some(key.id)) }
                        }
                        Button { importingKey = true } label: { Label("Import a key…", systemImage: "square.and.arrow.down") }
                    } else {
                        SecureField(hasSavedPassword ? "Saved (type to replace)" : "Password (optional)", text: $password)
                            .textContentType(.password)
                    }
                } footer: {
                    Text(usesKey ? "Keys are stored in the Keychain on this device only."
                                 : "Stored in the Keychain on this device only. Leave empty to be asked each time.")
                }

                Section {
                    TextField("e.g. tmux new -A -s main", text: $startupCommand)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Startup command")
                } footer: {
                    Text("Runs instead of the login shell. Leave empty for a shell.")
                }

                if let problem, loaded, !hostname.isEmpty || !username.isEmpty {
                    Section { Text(problem).foregroundStyle(.orange).font(.footnote) }
                }
            }
            .navigationTitle(original != nil ? "Edit host" : template != nil ? "Save host" : "New host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(problem != nil || saving)
                }
            }
            .sheet(isPresented: $importingKey) {
                KeyImportView { imported in
                    keys.append(imported)
                    keys.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    keyID = imported.id
                }
            }
            .alert("Couldn't save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
            .task { await load() }
        }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String, keyboard: UIKeyboardType = .default) -> some View {
        LabeledContent(label) {
            TextField(label, text: text, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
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
        loaded = true
    }

    private func save() async {
        guard problem == nil, let portNumber else { return }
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
