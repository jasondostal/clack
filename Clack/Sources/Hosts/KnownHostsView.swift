import SwiftUI
import UIKit

/// Trusted server keys: host:port, algorithm, fingerprint; forget one to be asked
/// about its key again on the next connection.
struct KnownHostsView: View {
    var store: KnownHostsStore = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [KnownHostEntry] = []
    @State private var pendingForget: KnownHostEntry?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if entries.isEmpty {
                    Text("No trusted host keys yet. A server's key is added here the first time you trust it.")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(entries) { entry in
                            row(entry)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) { pendingForget = entry } label: {
                                        Label("Forget", systemImage: "trash")
                                    }
                                }
                                .contextMenu {
                                    Button { UIPasteboard.general.string = entry.key.fingerprint } label: {
                                        Label("Copy fingerprint", systemImage: "doc.on.doc")
                                    }
                                    Button(role: .destructive) { pendingForget = entry } label: {
                                        Label("Forget", systemImage: "trash")
                                    }
                                }
                        }
                    } footer: {
                        Text("Swipe to forget a host. The next connection to it asks you to check its key again.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Known hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .confirmationDialog(
                "Forget \(pendingForget.map(endpoint) ?? "host")?",
                isPresented: Binding(get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }),
                titleVisibility: .visible,
                presenting: pendingForget
            ) { entry in
                Button("Forget host key", role: .destructive) { forget(entry) }
            } message: { _ in
                Text("The next connection asks you to trust its key again.")
            }
            .alert("Couldn't forget", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
            .onAppear { entries = store.all() }
        }
    }

    private func row(_ entry: KnownHostEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(endpoint(entry))
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(entry.key.algorithm)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(entry.key.fingerprint)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func endpoint(_ entry: KnownHostEntry) -> String {
        // Always show the port here: the list is about host:port pairs.
        entry.hostname.contains(":") ? "[\(entry.hostname)]:\(entry.port)" : "\(entry.hostname):\(entry.port)"
    }

    private func forget(_ entry: KnownHostEntry) {
        do {
            try store.forget(hostname: entry.hostname, port: entry.port)
            entries = store.all()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
