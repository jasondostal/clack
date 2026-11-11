import ClackSSH
import SwiftUI
import UIKit

/// A public key line on a recessed plate, with Copy and Share keycaps and its
/// fingerprint: what goes into a server's authorized_keys.
struct PublicKeyCard: View {
    let line: String
    @Environment(\.palette) private var p
    @State private var copied = false

    private var fingerprint: String? { try? SSHKeyFormat.fingerprint(publicKeyLine: line) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            MonoBlock(lines: [line])
                .accessibilityLabel("Public key: " + line)
            if let fingerprint {
                MonoBlock(caption: "Fingerprint", lines: [fingerprint], tint: p.textSecondary.color)
            }
            HStack(spacing: Space.s) {
                Button {
                    UIPasteboard.general.string = line
                    Haptics.key()
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                .accessibilityLabel(copied ? "Copied" : "Copy public key")
                ShareLink(item: line + "\n") {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                .accessibilityLabel("Share public key")
                Spacer(minLength: 0)
            }
            SectionNote("Add this line to ~/.ssh/authorized_keys on each server that should let this key in.",
                        symbol: "server.rack")
        }
    }
}

/// Generate a key on this device: Ed25519 (stored like an imported key) or, where
/// there is one, a Secure Enclave key (device-bound, never synced), with or without
/// Face ID / passcode for every use. Then shows the public key to copy or share.
struct KeyGenerateView: View {
    /// Debug (screenshots): start on this kind, and generate at once if `autoGenerate`.
    var startChoice: KeyChoice? = nil
    var autoGenerate = false
    let onCreate: (StoredKeyInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var choice: KeyChoice = .ed25519
    @State private var asksEachTime = false
    @State private var name = ""
    @State private var created: (info: StoredKeyInfo, line: String)?
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var started = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case name }
    enum KeyChoice: Hashable { case ed25519, enclave }

    /// nil: no enclave option on this build and device.
    private let enclave = DeviceKeyBackends.forGenerating
    private var enclaveIsSimulated: Bool { enclave?.id == .debugStandIn }
    private var device: String { UIDevice.current.model }

    private var defaultName: String {
        choice == .ed25519 ? "\(device) ed25519" : "\(device) Secure Enclave"
    }

    var body: some View {
        PanelScaffold(title: created == nil ? "New key" : "Key ready", closeLabel: created == nil ? "Cancel" : "Close",
                      close: { dismiss() }) {
            if created == nil {
                Button("Generate") { Task { await generate() } }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .disabled(saving)
                    .padding(.trailing, Space.s)
            } else {
                Button("Done") { dismiss() }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .padding(.trailing, Space.s)
            }
        } content: {
            if let created {
                result(created.info, line: created.line)
            } else {
                form
            }
        }
        .interactiveDismissDisabled(saving)
        .alert("Couldn't make the key", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .task {
            guard !started else { return }
            started = true
            if let startChoice { choice = startChoice == .enclave && enclave != nil ? .enclave : .ed25519 }
            if autoGenerate { await generate() }
        }
    }

    // MARK: Form

    @ViewBuilder private var form: some View {
        if enclave != nil {
            PanelSection("Kind") {
                ChoiceTiles(options: [
                    .init(value: KeyChoice.ed25519, title: "Ed25519",
                          detail: "A standard key, kept in the Keychain like an imported one.",
                          symbol: "key.horizontal"),
                    .init(value: KeyChoice.enclave, title: enclaveIsSimulated ? "Enclave (simulated)" : "Secure Enclave",
                          detail: enclaveIsSimulated
                            ? "Debug build, no Secure Enclave here: a software stand-in, for testing only."
                            : "Made inside this \(device)'s enclave. It can never leave this device.",
                          symbol: "lock.shield"),
                ], selection: $choice)
            }
        }
        PanelSection("Name") {
            PanelField(label: "Name", text: $name, placeholder: defaultName, field: Field.name, focus: $focus,
                       hint: "How the key is listed, and the comment on its public key line.",
                       submit: .done) { focus = nil }
        }
        if choice == .enclave {
            PanelSection("Each use") {
                ChoiceTiles(options: [
                    .init(value: false, title: "No prompt",
                          detail: "Signs whenever Clack connects while this \(device) is unlocked.",
                          symbol: "bolt"),
                    .init(value: true, title: "Ask each time",
                          detail: "Face ID, Touch ID or the passcode for every sign-in.",
                          symbol: "faceid"),
                ], selection: $asksEachTime)
                SectionNote("Set when the key is made; it can't be changed later.")
            }
            SectionNote(enclaveIsSimulated
                        ? "Simulated: this debug build stores a software P-256 key in the Keychain on this device only, in place of a Secure Enclave key. Never use it for anything real."
                        : "The private key never leaves the Secure Enclave: it can't be exported, backed up or synced, and is gone for good if you delete it or erase this \(device). Servers that trust it will then need a new key.",
                        symbol: enclaveIsSimulated ? "hammer" : "lock.shield")
        } else {
            SectionNote(CredentialStore.shared.synchronizes
                        ? "Stored in iCloud Keychain like an imported key, and syncs to your devices that have Sync keys and passwords on. No passphrase: the Keychain protects it."
                        : "Stored in the Keychain on this device only, like an imported key. No passphrase: the Keychain protects it.",
                        symbol: "lock")
        }
    }

    // MARK: Result

    @ViewBuilder private func result(_ info: StoredKeyInfo, line: String) -> some View {
        PanelSection("Key") {
            KeySummaryRow(key: info)
                .cardBackground()
        }
        PanelSection("Public key") {
            PublicKeyCard(line: line)
        }
    }

    private func generate() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        focus = nil
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let keyName = trimmed.isEmpty ? defaultName : trimmed
        do {
            let made: (info: StoredKeyInfo, publicKeyLine: String)
            if choice == .enclave, let enclave {
                made = try await CredentialStore.shared.generateDeviceKey(
                    name: keyName, requiresUserPresence: asksEachTime, backend: enclave)
            } else {
                made = try await CredentialStore.shared.generateEd25519Key(name: keyName)
            }
            Haptics.key()
            created = (made.info, made.publicKeyLine)
            onCreate(made.info)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Icon, name and kind of a key, as one card row.
struct KeySummaryRow: View {
    let key: StoredKeyInfo
    var detail: String? = nil
    @Environment(\.palette) private var p

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            KeyGlyph(kind: key.kind)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(key.name)
                    .font(Typeface.mono(15, .medium, relativeTo: .body))
                    .foregroundStyle(p.text.color)
                    .lineLimit(2)
                KeyKindLabel(kind: key.kind, keyType: key.keyType)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(minHeight: 60)
        .accessibilityElement(children: .combine)
    }
}

/// The square key icon: a key for OpenSSH keys, a shield for device-bound ones.
struct KeyGlyph: View {
    let kind: StoredKeyKind
    @Environment(\.palette) private var p

    var body: some View {
        Image(systemName: kind.isDeviceBound ? "lock.shield.fill" : "key.horizontal.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(p.accent.color)
            .frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous).fill(p.raised.color))
            .accessibilityHidden(true)
    }
}

/// "Secure Enclave · this device only" (plus "asks each time"); for an ordinary key,
/// its type ("Ed25519", "RSA 3072") when known.
struct KeyKindLabel: View {
    let kind: StoredKeyKind
    var keyType: String? = nil
    @Environment(\.palette) private var p

    var body: some View {
        if kind.badge == nil, let keyType {
            Text(keyType)
                .font(Typeface.mono(12, .medium, relativeTo: .footnote))
                .foregroundStyle(p.textSecondary.color)
                .accessibilityLabel(keyType.replacingOccurrences(of: "RSA ", with: "RSA, ") + (keyType.hasPrefix("RSA") ? " bits" : ""))
        } else if let badge = kind.badge {
            Label(badge + (kind.requiresUserPresence ? " \u{00B7} asks each time" : ""),
                  systemImage: kind.requiresUserPresence ? "faceid" : "cpu")
                .labelStyle(TightLabelStyle())
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.accent.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One key: its kind, public key (copy / share), the hosts that use it, and Delete.
struct KeyDetailView: View {
    let key: StoredKeyInfo
    let users: [String]
    let synced: Bool
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var line: String?
    @State private var problem: String?
    @State private var confirmation: ConfirmationRequest?

    var body: some View {
        PanelScaffold(title: key.name, close: { dismiss() }) {
            EmptyView()
        } content: {
            PanelSection("Key") {
                KeySummaryRow(key: key, detail: users.isEmpty ? "Not used by any host" : "Used by " + users.joined(separator: ", "))
                    .cardBackground()
                SectionNote(key.kind.isDeviceBound
                            ? "The private key stays in this device's Secure Enclave. It never syncs and can't be exported."
                            : synced ? "Kept in iCloud Keychain; syncs to your devices with Sync keys and passwords on. The private key can't be read back out of Clack."
                                     : "Kept in the Keychain on this device only. The private key can't be read back out of Clack.",
                            symbol: key.kind.isDeviceBound ? "lock.shield" : "lock")
            }
            PanelSection("Public key") {
                if let line {
                    PublicKeyCard(line: line)
                } else if let problem {
                    FieldProblem(text: problem)
                }
            }
            Button {
                confirmation = KeyListView.deleteRequest(key: key, users: users, synced: synced) {
                    onDelete()
                    dismiss()
                }
            } label: {
                Label("Delete key", systemImage: "trash").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .destructive))
        }
        .confirmationPanel($confirmation)
        .task {
            do {
                line = try await CredentialStore.shared.publicKeyLine(id: key.id)
                if line == nil { problem = "This key isn't in the Keychain any more." }
            } catch {
                problem = "Couldn't read the public key: " + error.localizedDescription
            }
        }
    }
}
