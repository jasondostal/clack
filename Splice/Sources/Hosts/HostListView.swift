import SpliceTransport
import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var hosts: HostStore
    let openSession: (SessionTarget) -> Void
    /// Open the new-host editor on appear (debug screenshots).
    var startEditing = false

    @State private var editing: EditTarget?
    @State private var showingKeys = false
    @State private var pendingDelete: HostProfile?
    @State private var errorMessage: String?

    enum EditTarget: Identifiable {
        case new
        case existing(HostProfile)
        var id: String {
            switch self {
            case .new: return "new"
            case .existing(let host): return host.id.uuidString
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if hosts.hosts.isEmpty {
                    empty
                } else {
                    list
                }
            }
            .navigationTitle("Hosts")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingKeys = true } label: { Label("Keys", systemImage: "key") }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { openSession(.demo) } label: { Label("Demo session", systemImage: "terminal") }
                    Button { editing = .new } label: { Label("Add host", systemImage: "plus") }
                }
            }
            .sheet(item: $editing) { target in
                switch target {
                case .new: HostEditorView(original: nil)
                case .existing(let host): HostEditorView(original: host)
                }
            }
            .sheet(isPresented: $showingKeys) { KeyListView() }
            .onAppear { if startEditing && editing == nil { editing = .new } }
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

    private var list: some View {
        List {
            ForEach(hosts.hosts) { host in
                Button { openSession(.host(host)) } label: { HostRow(host: host) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { pendingDelete = host } label: { Label("Delete", systemImage: "trash") }
                        Button { editing = .existing(host) } label: { Label("Edit", systemImage: "pencil") }
                            .tint(.gray)
                    }
                    .contextMenu {
                        Button { openSession(.host(host)) } label: { Label("Connect", systemImage: "play") }
                        Button { editing = .existing(host) } label: { Label("Edit", systemImage: "pencil") }
                        Button(role: .destructive) { pendingDelete = host } label: { Label("Delete", systemImage: "trash") }
                    }
            }
            .onMove { source, destination in
                do { try hosts.move(fromOffsets: source, toOffset: destination) } catch { errorMessage = error.localizedDescription }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var empty: some View {
        VStack(spacing: 18) {
            Image(systemName: "server.rack")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No hosts yet")
                .font(.title3.weight(.semibold))
            Button { editing = .new } label: { Label("Add a host", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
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
                Text(host.name.isEmpty ? host.hostname : host.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(address)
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

    private var address: String {
        let base = "\(host.username)@\(host.hostname)"
        return host.port == 22 ? base : "\(base):\(host.port)"
    }

    private var authSymbol: String {
        switch host.auth {
        case .password: return "ellipsis.rectangle"
        case .key: return "key.horizontal"
        }
    }
}
