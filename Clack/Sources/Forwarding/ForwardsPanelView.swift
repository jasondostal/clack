import ClackTransport
import SwiftUI

/// What iOS lets forwards do, said once wherever forwards are shown or edited.
enum ForwardsWording {
    static let foregroundOnly = "Forwards listen on this device only (127.0.0.1), while Clack is open and an SSH session to the host is connected. iOS pauses Clack in the background and the forwards stop until you come back to it."
    static let notOverMosh = "Forwards need an SSH session: they don't run while this host connects with mosh."
}

/// A host's port forwards: each rule with its live state (listening, or why not; how
/// many connections) while a session to the host is up, and a way to use it on this
/// device (copy localhost:port, open in Safari). A standalone panel, reachable from the
/// host card and the editor; the session screen can show it as is (see
/// `ForwardsIndicator`).
struct ForwardsPanelView: View {
    let host: HostProfile
    /// A session to show instead of looking one up (tests, screenshots).
    var session: ForwardSession? = nil

    @ObservedObject private var registry = ForwardsRegistry.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    private var live: ForwardSession? { session ?? registry.session(for: host.id) }

    var body: some View {
        PanelScaffold(title: "Port forwards", close: { dismiss() }) {
            EmptyView()
        } content: {
            if let live {
                LiveForwardsList(session: live)
            } else {
                notRunning
            }
            SectionNote(ForwardsWording.foregroundOnly, symbol: "iphone")
        }
    }

    @ViewBuilder private var notRunning: some View {
        PanelSection(host.displayName) {
            if host.forwards.isEmpty {
                EmptyCard(symbol: "arrow.left.arrow.right", title: "No forwards",
                          message: "Add them in the host editor, under Port forwards.")
            } else {
                VStack(spacing: Space.s) {
                    ForEach(host.forwards) { rule in
                        ForwardRowCard(row: ForwardRowState(rule: rule, state: .stopped), showsState: false)
                    }
                }
                SectionNote(host.carrier == .mosh ? ForwardsWording.notOverMosh
                                                  : "Not running: they start when you connect to \(host.displayName) over SSH.",
                            symbol: "pause.circle")
            }
        }
    }
}

/// The rows of a live session, kept up to date.
private struct LiveForwardsList: View {
    @ObservedObject var session: ForwardSession

    var body: some View {
        PanelSection(session.hostName) {
            VStack(spacing: Space.s) {
                ForEach(session.rows) { row in
                    ForwardRowCard(row: row, showsState: true)
                }
            }
            SectionNote(session.ended ? "The session ended, so these stopped." : session.summary,
                        symbol: session.ended ? "stop.circle" : "dot.radiowaves.left.and.right")
        }
    }
}

/// One forward: what it is, its state, its traffic, and how to use it.
struct ForwardRowCard: View {
    let row: ForwardRowState
    let showsState: Bool
    @State private var copied = false
    @Environment(\.openURL) private var openURL
    @Environment(\.palette) private var p

    private var tint: Color {
        switch row.state {
        case .listening: return p.live.color
        case .failed: return p.error.color
        case .starting: return p.stalled.color
        case .stopped: return p.textTertiary.color
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(row.rule.label ?? (row.rule.kind == .dynamic ? "SOCKS proxy" : "Forward"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(p.text.color)
                    .lineLimit(1)
                CarrierBadge(label: row.rule.kind == .dynamic ? "-D" : "-L")
                Spacer(minLength: Space.s)
                if showsState { stateChip }
            }
            Text(row.rule.summary)
                .font(Typeface.mono(14, relativeTo: .subheadline))
                .foregroundStyle(p.textSecondary.color)
                .lineLimit(2)
                .truncationMode(.middle)
            if showsState, let connections = row.connectionsText {
                Label(connections, systemImage: "arrow.left.arrow.right")
                    .labelStyle(TightLabelStyle())
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
            }
            if showsState, case .failed(let reason) = row.state {
                FieldProblem(text: reason)
            } else if showsState, let error = row.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .labelStyle(TightLabelStyle())
                    .font(.footnote)
                    .foregroundStyle(p.error.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsState, row.state == .listening {
                AdaptiveStack(spacing: Space.s) {
                    Button {
                        UIPasteboard.general.string = row.address
                        Haptics.key()
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : row.address, systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(Typeface.mono(13, .semibold, relativeTo: .footnote))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    .accessibilityLabel("Copy \(row.address)")
                    if let url = row.browserURL {
                        Button { openURL(url) } label: {
                            Label("Open in Safari", systemImage: "safari").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    }
                }
                .padding(.top, Space.xxs)
            }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .accessibilityElement(children: .contain)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }

    private var stateChip: some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(row.stateText.uppercased())
                .font(Typeface.mono(10, .bold, relativeTo: .caption2))
                .tracking(0.8)
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(tint.opacity(0.12)))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.stateText)
    }
}

/// A small keycap for a session bar: the forwards' state at a glance (a dot and the
/// count listening); tapping opens `ForwardsPanelView`. Not wired into the session
/// screen yet (that screen belongs to another change): put it in the session bar beside
/// the Files key, shown when `ForwardsRegistry.shared.session(for: host.id)` is non-nil.
struct ForwardsIndicator: View {
    @ObservedObject var session: ForwardSession
    let action: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(session.listeningCount)")
                    .font(Typeface.mono(12, .semibold, relativeTo: .caption))
                Circle()
                    .fill(session.allListening ? p.live.color : p.error.color)
                    .frame(width: 6, height: 6)
            }
            .foregroundStyle(p.textSecondary.color)
            .frame(minWidth: 40, minHeight: 40)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Port forwards")
        .accessibilityValue(session.summary)
    }
}
