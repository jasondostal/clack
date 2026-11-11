import SwiftUI

/// The terminal: full screen, a slim bar with a close button, and an ended/error
/// panel. Knows only `TerminalSession` (and through it `TerminalTransport`), never
/// SSH, so any transport can be dropped in.
struct TerminalScreen: View {
    @ObservedObject var session: TerminalSession
    /// False while something modal (e.g. a host key question) is over the terminal.
    var inputEnabled = true
    var onClose: () -> Void

    private var wantsKeyboard: Bool {
        guard inputEnabled else { return false }
        if case .ended = session.state { return false }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            TerminalViewRepresentable(session: session, wantsKeyboard: wantsKeyboard)
                .padding(.horizontal, 3)
                .overlay { overlay }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Button {
                session.disconnect()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close session")

            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(session.title)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(Color(white: 0.06).ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private var statusColor: Color {
        switch session.state {
        case .running: return .green
        case .connecting, .idle: return .yellow
        case .ended(let failure): return failure == nil ? .gray : .red
        }
    }

    @ViewBuilder private var overlay: some View {
        switch session.state {
        case .idle, .running:
            EmptyView()
        case .connecting where inputEnabled:
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("Connecting to \(session.title)")
                    .font(.system(size: 14, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.12)))
        case .connecting:
            EmptyView()
        case .ended(let failure):
            EndedPanel(failure: failure, reconnect: { session.reconnect() }, back: onClose)
        }
    }
}

private struct EndedPanel: View {
    let failure: String?
    let reconnect: () -> Void
    let back: () -> Void

    var body: some View {
        // At the bottom, lightly dimmed, so the session's last output stays readable.
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.3)
            VStack(alignment: .leading, spacing: 14) {
                Label(failure == nil ? "Session ended" : "Connection failed",
                      systemImage: failure == nil ? "checkmark.circle" : "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(failure == nil ? Color.white : Color.red)
                if let failure {
                    Text(failure)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(10)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 12) {
                    Button(action: back) {
                        Text("Back to hosts").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button(action: reconnect) {
                        Label("Reconnect", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            }
            .padding(18)
            .frame(maxWidth: 420)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.11)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08)))
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}
