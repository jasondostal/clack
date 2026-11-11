import ClackTransport
import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var hosts: HostStore
    let openSession: (SessionTarget) -> Void
    /// The panel (sheet) on screen. Owned by the root so launch options can open one.
    @Binding var panel: Panel?
    /// A quick-connect host that worked, offered for saving.
    @Binding var saveOffer: HostProfile?

    @State private var pendingDelete: HostProfile?
    @State private var errorMessage: String?
    /// Opened once the quick-connect panel has finished closing.
    @State private var pendingSession: SessionTarget?

    enum Panel: Identifiable {
        case newHost
        case editHost(HostProfile)
        /// New host prefilled from a quick-connect session.
        case saveHost(HostProfile)
        case quickConnect(prefill: String)
        case keys
        case knownHosts

        var id: String {
            switch self {
            case .newHost: return "new"
            case .editHost(let host): return "edit-" + host.id.uuidString
            case .saveHost(let host): return "save-" + host.id.uuidString
            case .quickConnect: return "quick"
            case .keys: return "keys"
            case .knownHosts: return "known"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if hosts.hosts.isEmpty && saveOffer == nil {
                    empty
                } else {
                    list
                }
            }
            .navigationTitle("Hosts")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { panel = .keys } label: { Label("Keys", systemImage: "key") }
                    Button { panel = .knownHosts } label: { Label("Known hosts", systemImage: "checkmark.shield") }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { openSession(.demo) } label: { Label("Demo session", systemImage: "terminal") }
                    Button { panel = .quickConnect(prefill: "") } label: { Label("Quick connect", systemImage: "bolt") }
                    Button { panel = .newHost } label: { Label("Add host", systemImage: "plus") }
                }
            }
            .sheet(item: $panel, onDismiss: openPendingSession) { panel in
                switch panel {
                case .newHost: HostEditorView(original: nil)
                case .editHost(let host): HostEditorView(original: host)
                case .saveHost(let host): HostEditorView(original: nil, template: host)
                case .quickConnect(let prefill):
                    QuickConnectView(initialText: prefill) { pendingSession = .quick($0) }
                case .keys: KeyListView()
                case .knownHosts: KnownHostsView()
                }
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
    }

    private func openPendingSession() {
        guard let target = pendingSession else { return }
        pendingSession = nil
        openSession(target)
    }

    private var list: some View {
        List {
            if let offer = saveOffer {
                Section { saveOfferRow(offer) }
            }
            ForEach(hosts.hosts) { host in
                Button { openSession(.host(host)) } label: { HostRow(host: host) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { pendingDelete = host } label: { Label("Delete", systemImage: "trash") }
                        Button { panel = .editHost(host) } label: { Label("Edit", systemImage: "pencil") }
                            .tint(.gray)
                    }
                    .contextMenu {
                        Button { openSession(.host(host)) } label: { Label("Connect", systemImage: "play") }
                        Button { panel = .editHost(host) } label: { Label("Edit", systemImage: "pencil") }
                        Button(role: .destructive) { pendingDelete = host } label: { Label("Delete", systemImage: "trash") }
                    }
            }
            .onMove { source, destination in
                do { try hosts.move(fromOffsets: source, toOffset: destination) } catch { errorMessage = error.localizedDescription }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func saveOfferRow(_ host: HostProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Save this host?")
                        .font(.body.weight(.medium))
                    Text(HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username))
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button { saveOffer = nil } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Don't save")
            }
            Button {
                saveOffer = nil
                panel = .saveHost(host)
            } label: {
                Label("Save host…", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
    }

    private var empty: some View {
        VStack(spacing: 18) {
            Image(systemName: "server.rack")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No hosts yet")
                .font(.title3.weight(.semibold))
            Button { panel = .newHost } label: { Label("Add a host", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
            Button { panel = .quickConnect(prefill: "") } label: { Label("Quick connect", systemImage: "bolt") }
                .buttonStyle(.bordered)
            Button { openSession(.demo) } label: { Label("Try the demo session", systemImage: "terminal") }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func delete(_ host: HostProfile) {
        do {
            try hosts.delete(id: host.id)
        } catch {
            errorMessage = error.localizedDescription
        }
        Task { try? await CredentialStore.shared.deletePassword(hostID: host.id) }
    }
}

private struct HostRow: View {
    let host: HostProfile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: authSymbol)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.name.isEmpty ? host.hostname : host.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    if host.carrier == .mosh {
                        Text("mosh")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.5)))
                    }
                }
                Text(HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let command = host.startupCommand {
                    Text("$ " + command)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private var authSymbol: String {
        switch host.auth {
        case .password: return "ellipsis.rectangle"
        case .key: return "key.horizontal"
        }
    }
}
