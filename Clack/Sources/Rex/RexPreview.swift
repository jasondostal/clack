import ClackRex
import SwiftUI

/// A deliberately read-only snapshot. No terminal view, keyboard or second
/// connection. Dropping the sheet drops the output.
struct RexPreview: View {
    let pane: RexPane
    let isOpen: Bool
    let load: () async throws -> String
    let open: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var confirmation: ConfirmationRequest?
    @State private var refresh = UUID()
    @State private var text: String?
    @State private var updated: Date?
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            PanelHeader(title: "Preview", closeLabel: "Close preview", close: { dismiss() }) {
                Button { refresh = UUID() } label: {
                    if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(IconButtonStyle())
                .accessibilityLabel("Refresh preview")
                .disabled(loading)
            }
            VStack(alignment: .leading, spacing: Space.m) {
                Text(verbatim: pane.breadcrumb).font(.headline).lineLimit(2).truncationMode(.middle)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                output
                if failed {
                    FieldProblem(text: "Couldn’t read this pane. Go back and refresh the list.")
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.s) {
                            Label("Read-only", systemImage: "eye").fixedSize()
                            Spacer(minLength: 0)
                            if let updated { Text(updated, format: .dateTime.hour().minute().second()).fixedSize() }
                        }
                        Label("Read-only", systemImage: "eye")
                    }
                    .font(.footnote).foregroundStyle(p.textSecondary.color)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                }
                Button {
                    if pane.owner != nil && !isOpen { confirmation = pane.takeover(confirm: open) }
                    else { open() }
                } label: {
                    Label(isOpen ? "Return to session" : pane.owner == nil ? "Open pane" : "Take over…",
                          systemImage: isOpen ? "arrow.turn.up.left" : "terminal")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: pane.owner == nil || isOpen ? .primary : .secondary))
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .disabled(failed || text == nil)
            }
            .padding(.horizontal, Space.gutter).padding(.bottom, Space.s)
        }
        .foregroundStyle(p.text.color)
        .canvasBackground()
        .confirmationPanel($confirmation)
        .task(id: refresh) {
            loading = true
            defer { loading = false }
            do {
                let latest = try await load()
                try Task.checkCancellation()
                text = latest
                updated = Date()
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private var output: some View {
        GeometryReader { geometry in
            ScrollView {
                if let text {
                    Text(verbatim: text.isEmpty ? "No output yet" : text)
                        .font(Typeface.mono(14, relativeTo: .subheadline))
                        .foregroundStyle(p.terminal.foreground.color)
                        .textSelection(.enabled)
                        .padding(Space.m)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                }
            }
            .defaultScrollAnchor(.bottom)
            .id(updated)
        }
        .background(p.terminal.background.color)
        .clipShape(RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(p.stroke.color))
    }
}
