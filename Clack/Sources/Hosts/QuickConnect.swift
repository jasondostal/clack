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

    /// Also takes what people copy: `ssh [-p port] [-l user] user@host [-p port]` from a
    /// terminal and `ssh://user@host:port` links.
    static func parse(_ input: String) throws -> QuickConnectAddress {
        let text = normalized(input)
        // Host names never contain @; split at the last one.
        guard let at = text.lastIndex(of: "@") else { throw ParseError.missingUser }
        let username = String(text[..<at])
        guard !username.isEmpty, !username.contains(":"), !username.contains(where: \.isWhitespace) else { throw ParseError.missingUser }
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

        guard HostAddressInput.hostnameProblem(String(hostname)) == nil else { throw ParseError.missingHost }
        var port = 22
        if let portText {
            guard let value = Int(portText), (1...65535).contains(value) else { throw ParseError.badPort }
            port = value
        }
        return QuickConnectAddress(username: username, hostname: String(hostname), port: port)
    }

    /// `ssh …` commands and `ssh://` links as `user@host[:port]` (anything else trimmed,
    /// as it is). A port that isn't a number is kept so the parse can say it's bad.
    static func normalized(_ input: String) -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("ssh://") { return fromURLText(String(text.dropFirst(6))) }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.first == "ssh", words.count > 1 else { return text }
        var user: String?
        var port: String?
        var destination: String?
        // ssh(1) options that take a value (skipped with it, so it isn't taken for the host).
        let takesValue = Set("BbcDEeFIiJLlmOoPpQRSWw".map { "-" + String($0) })
        var index = 1
        while index < words.count {
            let word = words[index]
            if word == "-p" && index + 1 == words.count { return text }
            if word.hasPrefix("-p"), word.count > 2 {
                port = String(word.dropFirst(2))
                index += 1
            } else if word.hasPrefix("-l"), word.count > 2 {
                user = String(word.dropFirst(2))
                index += 1
            } else if word == "-p", index + 1 < words.count {
                port = words[index + 1]
                index += 2
            } else if word == "-l", index + 1 < words.count {
                user = words[index + 1]
                index += 2
            } else if takesValue.contains(word) {
                index += 2
            } else if word.hasPrefix("-") {
                index += 1
            } else {
                // The first plain word is the destination; anything after it is a command.
                if destination == nil { destination = word }
                index += 1
            }
        }
        guard var destination else { return text }
        if destination.lowercased().hasPrefix("ssh://") {
            destination = fromURLText(String(destination.dropFirst(6)))
        }
        if let user, !destination.contains("@") { destination = user + "@" + destination }
        guard let port else { return destination }
        // A port in the destination too: -p wins (as in ssh). Drop the destination's own.
        if let address = try? parse(destination) {
            return address.username + "@" + Self.hostPart(address.hostname) + ":" + port
        }
        return destination + ":" + port
    }

    /// `user[;params]@host[:port][/]`, percent-escapes decoded (the part after ssh://).
    private static func fromURLText(_ text: String) -> String {
        var rest = text
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        guard let at = rest.lastIndex(of: "@") else { return rest.removingPercentEncoding ?? rest }
        var user = String(rest[..<at])
        // RFC draft ssh URIs may carry ";fingerprint=…" after the user.
        if let colon = user.firstIndex(of: ":") { user = String(user[..<colon]) }
        if let semicolon = user.firstIndex(of: ";") { user = String(user[..<semicolon]) }
        let host = String(rest[rest.index(after: at)...])
        let login = (user.removingPercentEncoding ?? user).prefix { $0 != ":" }
        return login + "@" + (host.removingPercentEncoding ?? host)
    }

    private static func hostPart(_ hostname: String) -> String {
        hostname.contains(":") ? "[\(hostname)]" : hostname
    }

    /// What an `ssh://` link opens Quick connect with: `user@host[:port]`, or just the
    /// host when the link names no user. nil for any other link.
    static func prefill(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "ssh" else { return nil }
        let text = normalized(url.absoluteString)
        if let address = try? parse(text) {
            let host = hostPart(address.hostname)
            return address.port == 22 ? "\(address.username)@\(host)" : "\(address.username)@\(host):\(address.port)"
        }
        return text.isEmpty ? nil : text
    }
}

/// Connect once to user@host[:port] without saving a host first. A panel in the
/// app's style: X closes, Connect connects (once the address parses).
struct QuickConnectView: View {
    var initialText = ""
    let connect: (HostProfile) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var text = ""
    @State private var carrier: Carrier = .ssh
    @State private var usesKey = false
    @State private var keyID: UUID?
    @State private var keys: [StoredKeyInfo] = []
    @State private var loaded = false
    @State private var importingKey = false
    @State private var triedConnect = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case address }

    private var parsed: Result<QuickConnectAddress, Error> {
        Result { try QuickConnectAddress.parse(text) }
    }

    private var address: QuickConnectAddress? { try? parsed.get() }

    /// The parse problem, once there is something to judge: after Connect, after
    /// leaving the field, or as soon as the text has an @ (the user part is done).
    private var problem: String? {
        guard !text.isEmpty, case .failure(let error) = parsed else { return nil }
        guard triedConnect || focus != .address || text.contains("@") else { return nil }
        return error.localizedDescription
    }

    private var canConnect: Bool { address != nil && (!usesKey || keyID != nil) }

    var body: some View {
        PanelScaffold(title: "Quick connect", close: { dismiss() }) {
            Button("Connect", action: go)
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                .disabled(!canConnect)
                .padding(.trailing, Space.s)
        } content: {
            VStack(alignment: .leading, spacing: Space.s) {
                PanelField(label: "User and host", text: $text, placeholder: "user@host[:port]", mono: true,
                           keyboard: .URL, field: Field.address, focus: $focus, problem: problem,
                           hint: address == nil ? "Enter user@host or paste an SSH command or link." : nil,
                           submit: .go) { go() }
                if let address {
                    parsedSummary(address)
                }
            }
            PanelSection("Connect with") {
                ConnectionChoice(options: [
                    .init(value: Carrier.ssh, title: "SSH", detail: "Standard SSH. Reconnect if your network changes.",
                          symbol: "point.3.connected.trianglepath.dotted"),
                    .init(value: Carrier.mosh, title: "Mosh", detail: "Roam between networks. Requires mosh-server.",
                          symbol: "antenna.radiowaves.left.and.right"),
                ], selection: $carrier)
            }
            PanelSection("Sign in with") {
                ConnectionChoice(options: [
                    .init(value: false, title: "Password", detail: "Enter a password when connecting. It won’t be saved.",
                          symbol: "ellipsis.rectangle"),
                    .init(value: true, title: "Key", detail: keys.isEmpty ? "Import a private key to connect." : "Choose a private key.",
                          symbol: "key.horizontal"),
                ], selection: $usesKey)
                if usesKey {
                    if !keys.isEmpty {
                        KeyPicker(keys: keys, keyID: $keyID, problem: triedConnect && keyID == nil)
                    }
                    Button { focus = nil; importingKey = true } label: {
                        Label("Import a private key", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                }
            }
            SectionNote("You can save this host after you connect.", symbol: "info.circle")
        }
        .sheet(isPresented: $importingKey) {
            KeyImportView(initialText: "") { imported in
                keys.append(imported)
                keyID = imported.id
            }
            .environment(\.palette, p)
            .presentationBackground(p.canvas.color)
        }
        .onChange(of: text) { _, value in
            // A pasted URI can include a password. Keep only the connection fields.
            if value.lowercased().hasPrefix("ssh://"), value.contains("@") {
                text = QuickConnectAddress.normalized(value)
            }
        }
        .onChange(of: usesKey) { _, _ in focus = nil }
        .task {
            guard !loaded else { return }
            loaded = true
            text = initialText
            keys = (try? await CredentialStore.shared.listKeys()) ?? []
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !usesKey && !importingKey { focus = .address }
        }
    }

    /// What will be used, in words: so a typo shows before connecting.
    private func parsedSummary(_ address: QuickConnectAddress) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s) {
                summaryChip("user", address.username)
                summaryChip("host", address.hostname)
                summaryChip("port", String(address.port))
            }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Space.xs) {
                summaryChip("user", address.username)
                summaryChip("host", address.hostname)
                summaryChip("port", String(address.port))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("User \(address.username), host \(address.hostname), port \(address.port)")
    }

    private func summaryChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundStyle(p.textSecondary.color)
            Text(value).foregroundStyle(p.text.color).fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.mono(12, .medium, relativeTo: .caption))
        .padding(.horizontal, Space.s)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
    }

    private func go() {
        guard canConnect, case .success(let address) = parsed else {
            triedConnect = true
            Haptics.warning()
            return
        }
        let host = HostProfile(name: address.hostname, hostname: address.hostname, port: address.port,
                               username: address.username, auth: usesKey ? .key(id: keyID!) : .password,
                               carrier: carrier)
        connect(host)
        dismiss()
    }
}
