import ClackTransport
import SwiftUI

/// `user@host`, `user@host:port`, `user@[v6::addr]:port` (or a bare `user@v6::addr`).
struct QuickConnectAddress: Equatable {
    var username: String
    var hostname: String
    var port: Int

    enum ParseError: Error, Equatable, LocalizedError {
        case missingUser
        case missingHost
        case badPort

        var errorDescription: String? {
            switch self {
            case .missingUser: return "Include the user name: user@host."
            case .missingHost: return "Include the host after the @."
            case .badPort: return "The port must be 1 to 65535."
            }
        }
    }

    static func parse(_ input: String) throws -> QuickConnectAddress {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Host names never contain @; split at the last one.
        guard let at = text.lastIndex(of: "@") else { throw ParseError.missingUser }
        let username = String(text[..<at])
        guard !username.isEmpty, !username.contains(where: \.isWhitespace) else { throw ParseError.missingUser }
        let rest = text[text.index(after: at)...]

        var hostname: Substring
        var portText: Substring?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { throw ParseError.missingHost }
            hostname = rest[rest.index(after: rest.startIndex)..<close]
            let after = rest[rest.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { throw ParseError.badPort }
                portText = after.dropFirst()
            }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            hostname = rest[..<colon]
            portText = rest[rest.index(after: colon)...]
        } else {
            // No colon, or several (an IPv6 literal without brackets, so no port).
            hostname = rest
        }

        guard !hostname.isEmpty, !hostname.contains(where: \.isWhitespace) else { throw ParseError.missingHost }
        var port = 22
        if let portText {
            guard let value = Int(portText), (1...65535).contains(value) else { throw ParseError.badPort }
            port = value
        }
        return QuickConnectAddress(username: username, hostname: String(hostname), port: port)
    }
}

/// Connect once to user@host[:port] without saving a host first.
struct QuickConnectView: View {
    var initialText = ""
    let connect: (HostProfile) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var carrier: Carrier = .ssh
    @State private var keyID: UUID?
    @State private var keys: [StoredKeyInfo] = []
    @State private var loaded = false
    @FocusState private var focused: Bool

    private var parsed: Result<QuickConnectAddress, Error> {
        Result { try QuickConnectAddress.parse(text) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("user@host[:port]", text: $text)
                        .font(.system(.body, design: .monospaced))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(go)
                } footer: {
                    if !text.isEmpty, case .failure(let error) = parsed {
                        Text(error.localizedDescription).foregroundStyle(.orange)
                    } else {
                        // verbatim: a literal would turn user@host into a mail link.
                        Text(verbatim: "e.g. root@192.168.1.1, pi@raspberrypi.local:2222, admin@[fd00::1]")
                    }
                }

                Section {
                    CarrierPicker(carrier: $carrier)
                } footer: {
                    Text(CarrierPicker.note)
                }

                Section {
                    Picker("Sign in with", selection: $keyID) {
                        Text("Password").tag(UUID?.none)
                        ForEach(keys) { key in Text(key.name).tag(UUID?.some(key.id)) }
                    }
                } footer: {
                    Text(keyID == nil ? "You'll be asked for the password. It isn't saved."
                                      : "Uses the key from Keys.")
                }
            }
            .navigationTitle("Quick connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: go)
                        .disabled((try? parsed.get()) == nil)
                }
            }
            .task {
                guard !loaded else { return }
                loaded = true
                text = initialText
                keys = (try? await CredentialStore.shared.listKeys()) ?? []
                focused = true
            }
        }
    }

    private func go() {
        guard case .success(let address) = parsed else { return }
        let host = HostProfile(name: address.hostname, hostname: address.hostname, port: address.port,
                               username: address.username, auth: keyID.map { .key(id: $0) } ?? .password,
                               carrier: carrier)
        connect(host)
        dismiss()
    }
}

/// SSH or mosh, shared by the host editor and quick connect.
struct CarrierPicker: View {
    @Binding var carrier: Carrier

    static let note = "Mosh survives sleep and network changes; it needs mosh installed on the server."

    var body: some View {
        Picker("Connection", selection: $carrier) {
            Text("SSH").tag(Carrier.ssh)
            Text("Mosh").tag(Carrier.mosh)
        }
        .pickerStyle(.segmented)
    }
}
