import ClackTransport
import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var activity: HostActivityStore
    let openSession: (SessionTarget) -> Void
    /// The panel (sheet) on screen. Owned by the root so launch options can open one.
    @Binding var panel: Panel?
    /// A quick-connect host that worked, offered for saving.
    @Binding var saveOffer: HostProfile?

    @State private var pendingDelete: HostProfile?
    @State private var errorMessage: String?
    /// Opened once the quick-connect panel has finished closing.
    @State private var pendingSession: SessionTarget?
    @Environment(\.dynamicTypeSize) private var typeSize

    enum Panel: Identifiable {
        case newHost
        case editHost(HostProfile)
        /// New host prefilled from a quick-connect session.
        case saveHost(HostProfile)
        case quickConnect(prefill: String)
        case keys
        case knownHosts
        case settings

        var id: String {
            switch self {
            case .newHost: return "new"
            case .editHost(let host): return "edit-" + host.id.uuidString
            case .saveHost(let host): return "save-" + host.id.uuidString
            case .quickConnect: return "quick"
            case .keys: return "keys"
            case .knownHosts: return "known"
            case .settings: return "settings"
            }
        }
    }

    var body: some View {
        Group {
            if hosts.hosts.isEmpty && saveOffer == nil {
                GeometryReader { geometry in
                    ScrollView {
                        VStack(spacing: 0) {
                            header
                            Spacer(minLength: Space.xl)
                            EmptyHostsView(addHost: { panel = .newHost },
                                           quickConnect: { panel = .quickConnect(prefill: "") },
                                           demo: { openSession(.demo) })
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
                case .settings: SettingsView()
                }
            }
            .presentationBackground(Palette.current.canvas.color)
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.name ?? "host")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { host in
            Button("Delete host", role: .destructive) { delete(host) }
        } message: { _ in
            Text("Its saved password is deleted too. Imported keys stay in Keys.")
        }
        .alert("Couldn't save", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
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
                .foregroundStyle(Palette.current.text.color)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            Menu {
                Button { panel = .quickConnect(prefill: "") } label: { Label("Quick connect", systemImage: "bolt") }
                Button { openSession(.demo) } label: { Label("Demo session", systemImage: "terminal") }
                Divider()
                Button { panel = .keys } label: { Label("Keys", systemImage: "key") }
                Button { panel = .knownHosts } label: { Label("Known hosts", systemImage: "checkmark.shield") }
                Button { panel = .settings } label: { Label("Settings", systemImage: "gearshape") }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(IconButtonStyle())
            .accessibilityLabel("More")
            .accessibilityHint("Quick connect, demo session, keys, known hosts and settings")
            Button { panel = .newHost } label: { Image(systemName: "plus") }
                .buttonStyle(IconButtonStyle(prominent: true))
                .accessibilityLabel("Add host")
        }
        .padding(.leading, Space.gutter)
        .padding(.trailing, Space.s)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xs)
    }

    /// Looks like a prompt waiting for an address; opens quick connect.
    private var quickConnectBar: some View {
        let p = Palette.current
        return Button { panel = .quickConnect(prefill: "") } label: {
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
                        .font(Typeface.mono(14, relativeTo: .subheadline))
                        .foregroundStyle(p.textTertiary.color)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, Space.s)
            .padding(.horizontal, Space.m)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.surface.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(p.stroke.color, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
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
                quickConnectBar
                    .padding(.horizontal, Space.gutter)
                    .padding(.bottom, Space.s)
                if let offer = saveOffer {
                    saveOfferCard(offer)
                        .padding(.horizontal, Space.gutter)
                        .padding(.bottom, Space.s)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            ForEach(hosts.hosts) { host in
                HostCard(host: host, lastConnected: activity.lastConnected(host.id),
                         connect: { openSession(.host(host)) },
                         edit: { panel = .editHost(host) },
                         duplicate: { duplicate(host) },
                         delete: { pendingDelete = host })
                    .padding(.horizontal, Space.gutter)
                    .padding(.vertical, Space.xs + 1)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { pendingDelete = host } label: { Label("Delete", systemImage: "trash") }
                        Button { panel = .editHost(host) } label: { Label("Edit", systemImage: "pencil") }
                            .tint(Color(Palette.current.stroke.uiColor))
                    }
            }
            .onMove { source, destination in
                do { try hosts.move(fromOffsets: source, toOffset: destination) } catch { errorMessage = error.localizedDescription }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
    }

    private func saveOfferCard(_ host: HostProfile) -> some View {
        let p = Palette.current
        return VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Save this host?")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                    Text(HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username))
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button { saveOffer = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle())
                    .accessibilityLabel("Don't save")
            }
            Button {
                saveOffer = nil
                panel = .saveHost(host)
            } label: {
                Label("Save host", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        }
        .padding(Space.l)
        .cardBackground()
    }

    // MARK: Actions

    private func delete(_ host: HostProfile) {
        do {
            try hosts.delete(id: host.id)
        } catch {
            errorMessage = error.localizedDescription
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
    let connect: () -> Void
    let edit: () -> Void
    let duplicate: () -> Void
    let delete: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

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
        Button(action: connect) { content }
            .buttonStyle(CardButtonStyle())
            .contextMenu { menuItems(includeConnect: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Connects")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Edit", edit)
            .accessibilityAction(named: "Duplicate", duplicate)
            .accessibilityAction(named: "Delete", delete)
    }

    private var accessibilityText: String {
        var parts = [title, "over " + host.carrier.rawValue, endpoint]
        if let command = host.startupCommand { parts.append("runs " + command) }
        parts.append(LastConnectedText.describe(lastConnected).lowercased())
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private func menuItems(includeConnect: Bool) -> some View {
        if includeConnect {
            Button(action: connect) { Label("Connect", systemImage: "play") }
        }
        Button(action: edit) { Label("Edit", systemImage: "pencil") }
        Button(action: duplicate) { Label("Duplicate", systemImage: "plus.square.on.square") }
        Divider()
        Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
    }

    private var content: some View {
        let p = Palette.current
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(p.text.color)
                    .lineLimit(2)
                CarrierBadge(host.carrier)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Spacer(minLength: Space.s)
                Menu { menuItems(includeConnect: false) } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.textSecondary.color)
                        .frame(width: 44, height: 32)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityLabel("More for \(title)")
                .padding(.trailing, -Space.s)
            }
            Text(endpoint)
                .font(Typeface.mono(14, relativeTo: .subheadline))
                .foregroundStyle(p.textSecondary.color)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .truncationMode(.middle)
                .padding(.top, Space.xxs)
            if let command = host.startupCommand {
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
            Rectangle()
                .fill(p.stroke.color.opacity(0.7))
                .frame(height: 1)
                .padding(.top, Space.m)
            footerLayout {
                Label(LastConnectedText.describe(lastConnected), systemImage: "clock")
                if !typeSize.isAccessibilitySize { Spacer(minLength: Space.s) }
                Label(authLabel, systemImage: authSymbol)
            }
            .font(.footnote)
            .foregroundStyle(p.textTertiary.color)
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

    var body: some View {
        let p = Palette.current
        VStack(spacing: Space.xl) {
            KeycapIllustration()
                .accessibilityHidden(true)
            VStack(spacing: Space.s) {
                Text("Add your first host")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(p.text.color)
                    .multilineTextAlignment(.center)
                Text("Save a server once, then one tap gets you to its prompt. SSH or mosh, with a password or a key.")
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
    var body: some View {
        let p = Palette.current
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
