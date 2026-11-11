import SwiftUI
import UIKit

/// Trusted server keys: host:port, algorithm, fingerprint; forget one to be asked
/// about its key again on the next connection. A panel in the app's style.
struct KnownHostsView: View {
    var store: KnownHostsStore = .shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var entries: [KnownHostEntry] = []
    @State private var loaded = false
    @State private var confirmation: ConfirmationRequest?
    @State private var errorMessage: String?

    var body: some View {
        PanelScaffold(title: "Known hosts", close: { dismiss() }) {
            Color.clear.frame(width: 44, height: 44)
        } content: {
            if entries.isEmpty {
                if loaded {
                    EmptyCard(symbol: "checkmark.shield", title: "No trusted host keys yet",
                              message: "A server's key is added here the first time you check and trust it.")
                }
            } else {
                PanelSection("Trusted server keys") {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { CardDivider() }
                            row(entry)
                        }
                    }
                    .cardBackground()
                }
            }
            SectionNote("Each connection checks the server's key against this list, and warns if it changed. Forget a host after its server was reinstalled, to be asked again.",
                        symbol: "checkmark.shield")
        }
        .confirmationPanel($confirmation)
        .alert("Couldn't forget", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        // A key trusted or forgotten on another device (iCloud sync) shows up in place.
        .onReceive(NotificationCenter.default.publisher(for: KnownHostsStore.didChange, object: store)
            .receive(on: RunLoop.main)) { _ in
            if loaded { entries = store.all() }
        }
        .task {
            entries = store.all()
            loaded = true
            #if DEBUG
            if let host = LaunchOptions.forgetHost, let entry = entries.first(where: { $0.hostname == host }) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                confirmForget(entry)
            }
            #endif
        }
    }

    private func row(_ entry: KnownHostEntry) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(Self.endpoint(entry))
                    .font(Typeface.mono(15, .medium, relativeTo: .body))
                    .foregroundStyle(p.text.color)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(entry.key.algorithm)
                    .font(Typeface.mono(10, .bold, relativeTo: .caption2))
                    .tracking(0.6)
                    .foregroundStyle(p.textSecondary.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(p.raised.color))
                    .overlay(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
                Text(verbatim: entry.key.fingerprint)
                    .font(Typeface.mono(12, relativeTo: .caption))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button { confirmForget(entry) } label: { Image(systemName: "trash") }
                .buttonStyle(IconButtonStyle())
                .accessibilityLabel("Forget \(Self.endpoint(entry))")
                .padding(.top, -Space.xs)
                .padding(.trailing, -Space.s)
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.m)
        .padding(.vertical, Space.m)
        .contentShape(Rectangle())
        .contextMenu {
            Button { UIPasteboard.general.string = entry.key.fingerprint } label: {
                Label("Copy fingerprint", systemImage: "doc.on.doc")
            }
            Button(role: .destructive) { confirmForget(entry) } label: {
                Label("Forget", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Copy fingerprint") { UIPasteboard.general.string = entry.key.fingerprint }
        .accessibilityAction(named: "Forget") { confirmForget(entry) }
    }

    /// Always with the port: the list is about host:port pairs.
    static func endpoint(_ entry: KnownHostEntry) -> String {
        entry.hostname.contains(":") ? "[\(entry.hostname)]:\(entry.port)" : "\(entry.hostname):\(entry.port)"
    }

    private func confirmForget(_ entry: KnownHostEntry) {
        confirmation = ConfirmationRequest(
            title: "Forget \(Self.endpoint(entry))?",
            message: "The next connection to it asks you to check and trust its key again.",
            detailCaption: "Trusted key",
            detail: [entry.key.algorithm, entry.key.fingerprint],
            confirmTitle: "Forget key", confirmSymbol: "trash", destructive: true,
            confirm: { forget(entry) })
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
