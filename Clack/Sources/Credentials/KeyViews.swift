import SwiftUI
import UIKit

/// Imported private keys: list, import, delete.
struct KeyListView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var hosts: HostStore
    @State private var keys: [StoredKeyInfo] = []
    @State private var importing = false
    @State private var errorMessage: String?
    @State private var pendingDelete: StoredKeyInfo?

    var body: some View {
        NavigationStack {
            List {
                if keys.isEmpty {
                    Text("No keys yet. Import one by pasting an OpenSSH private key.")
                        .foregroundStyle(.secondary)
                }
                ForEach(keys) { key in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(key.name, systemImage: "key.horizontal")
                        let users = hostsUsing(key)
                        if !users.isEmpty {
                            Text("Used by " + users.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { pendingDelete = key } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            .navigationTitle("Keys")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { importing = true } label: { Label("Import", systemImage: "plus") }
                }
            }
            .sheet(isPresented: $importing) {
                KeyImportView { keys.append($0); sort() }
            }
            .confirmationDialog(
                "Delete \(pendingDelete?.name ?? "key")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { key in
                Button("Delete key", role: .destructive) { delete(key) }
            } message: { key in
                Text(Self.deleteWarning(users: hostsUsing(key)))
            }
            .alert("Keychain", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
            .task {
                do { keys = try await CredentialStore.shared.listKeys() } catch { errorMessage = error.localizedDescription }
            }
        }
    }

    /// What deleting a key does, naming the hosts that would be left without one.
    static func deleteWarning(users: [String]) -> String {
        switch users.count {
        case 0:
            return "The private key is removed from this device. This can't be undone."
        case 1:
            return "\(users[0]) uses this key and won't be able to connect until you pick another key for it. This can't be undone."
        default:
            return "\(users.joined(separator: ", ")) use this key and won't be able to connect until you pick another key for them. This can't be undone."
        }
    }

    private func hostsUsing(_ key: StoredKeyInfo) -> [String] {
        hosts.hosts.filter { $0.auth == .key(id: key.id) }.map(\.name)
    }

    private func sort() {
        keys.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func delete(_ key: StoredKeyInfo) {
        Task {
            do {
                try await CredentialStore.shared.deleteKey(id: key.id)
                keys.removeAll { $0.id == key.id }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Paste an OpenSSH private key (with optional passphrase) into the Keychain.
struct KeyImportView: View {
    let onImport: (StoredKeyInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var keyText = ""
    @State private var passphrase = ""
    @State private var errorMessage: String?
    @State private var saving = false

    private var looksValid: Bool {
        CredentialStore.looksLikeOpenSSHKey(keyText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("e.g. laptop ed25519", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    TextEditor(text: $keyText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 160)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let text = UIPasteboard.general.string { keyText = text }
                    } label: { Label("Paste from clipboard", systemImage: "doc.on.clipboard") }
                } header: {
                    Text("OpenSSH private key")
                } footer: {
                    if !keyText.isEmpty && !looksValid {
                        Text("Expected text starting with -----BEGIN OPENSSH PRIVATE KEY-----").foregroundStyle(.orange)
                    } else {
                        Text("Stored in the Keychain on this device only.")
                    }
                }
                Section("Passphrase") {
                    SecureField("Only if the key is encrypted", text: $passphrase)
                }
            }
            .navigationTitle("Import key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { Task { await save() } }
                        .disabled(!looksValid || saving)
                }
            }
            .alert("Couldn't import", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        do {
            let info = try await CredentialStore.shared.importKey(
                name: trimmedName.isEmpty ? "key" : trimmedName,
                openSSH: keyText,
                passphrase: passphrase.isEmpty ? nil : passphrase)
            keyText = ""
            passphrase = ""
            onImport(info)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
