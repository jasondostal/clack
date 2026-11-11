import SwiftUI
import UIKit

/// Private keys: list, generate, import, delete. A panel in the app's style: X
/// closes, New opens the generate panel, Import the import panel; a key opens its
/// panel (public key to copy or share); each key's trash asks before deleting and
/// names the hosts that use it.
struct KeyListView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @EnvironmentObject private var hosts: HostStore
    @State private var keys: [StoredKeyInfo] = []
    @State private var loaded = false
    @State private var importing = false
    @State private var generating = false
    @State private var shown: StoredKeyInfo?
    @State private var errorMessage: String?
    @State private var confirmation: ConfirmationRequest?
    @AppStorage(CredentialStore.synchronizesKey) private var keysSync = false

    var body: some View {
        PanelScaffold(title: "Keys", close: { dismiss() }) {
            Button { generating = true } label: { Label("New", systemImage: "plus") }
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .padding(.trailing, Space.s)
                .accessibilityLabel("New key")
        } content: {
            if keys.isEmpty {
                if loaded {
                    EmptyCard(symbol: "key.horizontal", title: "No keys yet",
                              message: "Make a key on this iPhone with New, or import an OpenSSH private key by pasting it. Hosts can then sign in with it instead of a password.")
                }
            } else {
                PanelSection("Private keys") {
                    VStack(spacing: 0) {
                        ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                            if index > 0 { CardDivider() }
                            row(key)
                        }
                    }
                    .cardBackground()
                }
            }
            HStack {
                Button { importing = true } label: { Label("Import a private key", systemImage: "square.and.arrow.down") }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                Spacer(minLength: 0)
            }
            SectionNote((keysSync
                        ? "Keys are kept in iCloud Keychain and sync to your devices that have Sync keys and passwords on (Settings)."
                        : "Keys are kept in the Keychain on this device only. They don't sync (see Sync keys and passwords in Settings).")
                        + " Secure Enclave keys never leave this device and never sync. Private keys can't be read back out of Clack; tap a key for its public key.",
                        symbol: "lock")
        }
        .sheet(isPresented: $importing) {
            KeyImportView(initialText: debugImportText) { keys.append($0); sort() }
                .environment(\.palette, p)
        }
        .sheet(isPresented: $generating) {
            KeyGenerateView(startChoice: debugGenerate.choice, autoGenerate: debugGenerate.generate) { keys.append($0); sort() }
                .environment(\.palette, p)
        }
        .sheet(item: $shown) { key in
            KeyDetailView(key: key, users: hostsUsing(key), synced: keysSync && !key.kind.isDeviceBound) { delete(key) }
                .environment(\.palette, p)
        }
        .confirmationPanel($confirmation)
        .alert("Keychain", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .task {
            do { keys = try await CredentialStore.shared.listKeys() } catch { errorMessage = error.localizedDescription }
            loaded = true
            #if DEBUG
            if LaunchOptions.keyImport != nil { importing = true }
            if LaunchOptions.keyGenerate != nil { generating = true }
            if let name = LaunchOptions.keyDetail { shown = keys.first { $0.name == name } }
            if let name = LaunchOptions.keyDelete, let key = keys.first(where: { $0.name == name }) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                confirmDelete(key)
            }
            #endif
        }
    }

    private var debugGenerate: (choice: KeyGenerateView.KeyChoice?, generate: Bool) {
        #if DEBUG
        switch LaunchOptions.keyGenerate {
        case "ed25519": return (.ed25519, true)
        case "enclave": return (.enclave, true)
        case "enclave-form": return (.enclave, false)
        default: return (nil, false)
        }
        #else
        return (nil, false)
        #endif
    }

    private var debugImportText: String {
        #if DEBUG
        switch LaunchOptions.keyImport {
        case "bad": return "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK3Y laptop (a public key, not the private one)"
        case "filled": return KeyImportView.sampleText
        default: return ""
        }
        #else
        return ""
        #endif
    }

    private func row(_ key: StoredKeyInfo) -> some View {
        let users = hostsUsing(key)
        return HStack(alignment: .center, spacing: Space.m) {
            Button { shown = key } label: {
                HStack(alignment: .center, spacing: Space.m) {
                    KeyGlyph(kind: key.kind)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(key.name)
                            .font(Typeface.mono(15, .medium, relativeTo: .body))
                            .foregroundStyle(p.text.color)
                            .lineLimit(2)
                        KeyKindLabel(kind: key.kind)
                        Text(users.isEmpty ? "Not used by any host" : "Used by " + users.joined(separator: ", "))
                            .font(.footnote)
                            .foregroundStyle(users.isEmpty ? p.textTertiary.color : p.textSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { confirmDelete(key) } label: { Image(systemName: "trash") }
                .buttonStyle(IconButtonStyle())
                .accessibilityLabel("Delete \(key.name)")
                .padding(.trailing, -Space.s)
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.m)
        .padding(.vertical, Space.s)
        .frame(minHeight: 60)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { shown = key }
        .accessibilityAction(named: "Show public key") { shown = key }
        .accessibilityAction(named: "Delete") { confirmDelete(key) }
    }

    /// What deleting a key does, naming the hosts that would be left without one.
    /// `synced`: Sync keys and passwords is on, so the delete reaches every device.
    /// `deviceBound`: a Secure Enclave key, which nothing can bring back.
    static func deleteWarning(users: [String], synced: Bool = false, deviceBound: Bool = false) -> String {
        if deviceBound {
            let gone = "This key exists only in this device's Secure Enclave: once deleted it can't be recovered, and no backup or other device has it."
            switch users.count {
            case 0: return gone + " Servers that trust it will need a new key."
            case 1: return gone + " \(users[0]) uses it and won't be able to connect until you pick another key for it."
            default: return gone + " \(users.joined(separator: ", ")) use it and won't be able to connect until you pick another key for them."
            }
        }
        let everywhere = synced ? " It's deleted from your other devices too (iCloud Keychain)." : ""
        switch users.count {
        case 0:
            return (synced ? "The private key is removed from this device and your other devices (iCloud Keychain)."
                           : "The private key is removed from this device.") + " This can't be undone."
        case 1:
            return "\(users[0]) uses this key and won't be able to connect until you pick another key for it.\(everywhere) This can't be undone."
        default:
            return "\(users.joined(separator: ", ")) use this key and won't be able to connect until you pick another key for them.\(everywhere) This can't be undone."
        }
    }

    private func confirmDelete(_ key: StoredKeyInfo) {
        confirmation = Self.deleteRequest(key: key, users: hostsUsing(key), synced: keysSync) { delete(key) }
    }

    /// The "Delete key?" card, for the list and the key's own panel.
    static func deleteRequest(key: StoredKeyInfo, users: [String], synced: Bool,
                              confirm: @escaping () -> Void) -> ConfirmationRequest {
        let deviceBound = key.kind.isDeviceBound
        return ConfirmationRequest(
            title: "Delete \u{201C}\(key.name)\u{201D}?",
            message: deleteWarning(users: users, synced: synced && !deviceBound, deviceBound: deviceBound),
            detailCaption: users.isEmpty ? nil : (users.count == 1 ? "Host left without a key" : "Hosts left without a key"),
            detail: users,
            confirmTitle: "Delete key", confirmSymbol: "trash", destructive: true,
            confirm: confirm)
    }

    private func hostsUsing(_ key: StoredKeyInfo) -> [String] {
        hosts.hosts.filter { $0.auth == .key(id: key.id) }.map { $0.name.isEmpty ? $0.hostname : $0.name }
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
    var initialText = ""
    let onImport: (StoredKeyInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var name = ""
    @State private var keyText = ""
    @State private var passphrase = ""
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var loaded = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case name, key, passphrase }

    /// Screenshot text: the OpenSSH armour around a placeholder, not a key.
    static let sampleText = """
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
    QyNTUxOQAAACBzYW1wbGUga2V5IGZvciBzY3JlZW5zaG90cyBub3QgYSBrZXkAAAAA
    -----END OPENSSH PRIVATE KEY-----
    """

    private var trimmed: String { keyText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var looksValid: Bool { CredentialStore.looksLikeOpenSSHKey(trimmed) }

    var body: some View {
        PanelScaffold(title: "Import key", closeLabel: "Cancel", close: { dismiss() }) {
            Button("Import") { Task { await save() } }
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .disabled(!looksValid || saving)
                .padding(.trailing, Space.s)
        } content: {
            PanelSection("Private key") {
                keyWell
                HStack(spacing: Space.s) {
                    Button {
                        if let text = UIPasteboard.general.string { keyText = text }
                    } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                        .accessibilityLabel("Paste key from clipboard")
                    if !keyText.isEmpty {
                        Button { keyText = "" } label: { Label("Clear", systemImage: "xmark") }
                            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    }
                    Spacer(minLength: 0)
                }
                keyStatus
            }
            PanelSection("Name") {
                PanelField(label: "Name", text: $name, placeholder: "e.g. laptop ed25519", field: Field.name,
                           focus: $focus, hint: "How the key is listed. \u{201C}key\u{201D} if empty.",
                           submit: .next) { focus = .passphrase }
            }
            PanelSection("Passphrase") {
                PanelField(label: "Passphrase", text: $passphrase,
                           placeholder: isEncrypted == false ? "Not needed for this key" : "Only if the key is encrypted",
                           secure: true, contentType: .password, field: Field.passphrase, focus: $focus,
                           hint: "Saved with the key, so you aren't asked each time. Leave empty to be asked when connecting.",
                           submit: .done) { focus = nil }
            }
        }
        .alert("Couldn't import", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            keyText = initialText
        }
    }

    /// nil when there's no key to judge.
    private var isEncrypted: Bool? {
        looksValid ? OpenSSHKeyInfo.isEncrypted(trimmed) : nil
    }

    private var keyWell: some View {
        let problem = !keyText.isEmpty && !looksValid
        return ZStack(alignment: .topLeading) {
            TextEditor(text: $keyText)
                .font(Typeface.mono(12, relativeTo: .footnote))
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .scrollContentBackground(.hidden)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .key)
                .frame(minHeight: 150)
                .accessibilityLabel("OpenSSH private key")
            if keyText.isEmpty {
                Text(verbatim: "-----BEGIN OPENSSH PRIVATE KEY-----\n…\n-----END OPENSSH PRIVATE KEY-----")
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
            .strokeBorder(problem ? p.error.color : focus == .key ? p.accent.color : p.stroke.color,
                          lineWidth: problem || focus == .key ? 1.5 : 1))
    }

    @ViewBuilder private var keyStatus: some View {
        if keyText.isEmpty {
            SectionNote("Paste the whole private key file (id_ed25519, not the .pub). It's stored in "
                        + (CredentialStore.shared.synchronizes ? "iCloud Keychain, and syncs to your devices." : "the Keychain on this device only."))
        } else if !looksValid {
            FieldProblem(text: "That isn't an OpenSSH private key. It should start with -----BEGIN OPENSSH PRIVATE KEY-----.")
        } else {
            Label {
                Text(isEncrypted == true ? "OpenSSH private key, encrypted: enter its passphrase below."
                                         : "OpenSSH private key, not encrypted.")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            .font(.footnote)
            .foregroundStyle(p.live.color)
            .fixedSize(horizontal: false, vertical: true)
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

/// Choose one of the imported keys: a field-like menu.
struct KeyPicker: View {
    let keys: [StoredKeyInfo]
    @Binding var keyID: UUID?
    var problem = false
    @Environment(\.palette) private var p

    private var chosen: StoredKeyInfo? { keys.first { $0.id == keyID } }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Menu {
                ForEach(keys) { key in
                    Button { keyID = key.id } label: {
                        if key.id == keyID { Label(key.menuTitle, systemImage: "checkmark") } else { Text(key.menuTitle) }
                    }
                }
                if keys.isEmpty { Text("No keys yet") }
            } label: {
                HStack {
                    Image(systemName: "key.horizontal")
                        .foregroundStyle(p.textSecondary.color)
                    Text(chosen?.name ?? "Choose a key")
                        .font(Typeface.mono(15, relativeTo: .body))
                        .foregroundStyle(chosen == nil ? p.textTertiary.color : p.text.color)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(p.textSecondary.color)
                }
                .modifier(FieldWell(focused: false, problem: problem))
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Key: " + (chosen?.name ?? "none chosen"))
            if problem { FieldProblem(text: "Choose a key, or sign in with a password.") }
        }
    }
}

extension StoredKeyInfo {
    /// The key's name in a key menu; device-bound keys say so.
    var menuTitle: String { kind.isDeviceBound ? name + " \u{00B7} Secure Enclave" : name }
}
