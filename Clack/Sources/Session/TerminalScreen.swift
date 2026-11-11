import SwiftUI

/// The terminal: full screen, a slim bar with a close button, and an ended/error
/// panel. Knows only `TerminalSession` (and through it `TerminalTransport`), never
/// SSH, so any transport can be dropped in.
struct TerminalScreen: View {
    @ObservedObject var session: TerminalSession
    /// Shown in the bar: "ssh", "mosh", "demo".
    var carrierLabel: String?
    /// False while something modal (e.g. a host key question) is over the terminal.
    var inputEnabled = true
    var onClose: () -> Void

    private var wantsKeyboard: Bool {
        guard inputEnabled else { return false }
        if case .ended = session.state { return false }
        return true
    }

    var body: some View {
        GeometryReader { geometry in
            // Portrait on a notch / Dynamic Island phone: the top inset is a band the
            // terminal can't use, so the bar goes there, either side of the island,
            // instead of adding a second band below it.
            let topInset = geometry.safeAreaInsets.top
            let inEars = topInset >= 44
            VStack(spacing: 0) {
                if inEars {
                    earBar(height: topInset, width: geometry.size.width)
                } else {
                    bar
                }
                TerminalViewRepresentable(session: session, wantsKeyboard: wantsKeyboard)
                    .padding(.horizontal, 3)
                    .overlay(alignment: .top) { linkBanner }
                    .overlay { overlay }
            }
            .ignoresSafeArea(.container, edges: inEars ? .top : [])
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    // MARK: Bar

    private var closeButton: some View {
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
    }

    private var statusDot: some View {
        Circle()
            .fill(statusColor)
            .frame(width: 7, height: 7)
    }

    private var titleText: some View {
        Text(session.title)
            .font(.system(size: 13, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder private var carrierBadge: some View {
        if let carrierLabel {
            Text(carrierLabel)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.7))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .overlay(Capsule().stroke(Color.white.opacity(0.25)))
                .accessibilityLabel("over " + carrierLabel)
        }
    }

    /// Predicted echo: Adaptive / Always / Never, saved for the app and applied to the
    /// running session at once. Only when its transport offers predictions.
    @ViewBuilder private var predictionMenu: some View {
        if session.offersPredictions {
            Menu {
                Picker(selection: Binding(
                    get: { session.predictionMode },
                    set: { mode in
                        AppSettings.setPredictionMode(mode)
                        session.setPredictionMode(mode)
                    })
                ) {
                    ForEach(PredictionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    Text("Predictive echo")
                }
                .pickerStyle(.inline)
                Text(session.predictionMode.detail)
            } label: {
                Image(systemName: session.predictionMode == .never ? "bolt.slash" : "bolt.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Predictive echo: " + session.predictionMode.title)
        }
    }

    /// Landscape (and phones without a notch): one slim row above the terminal.
    private var bar: some View {
        HStack(spacing: 10) {
            closeButton
            statusDot
            titleText
            carrierBadge
            Spacer(minLength: 0)
            predictionMenu
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(Color(white: 0.06).ignoresSafeArea(edges: [.top, .horizontal]))
    }

    /// Portrait with a notch / island: close, status and carrier left of the island,
    /// the title right of it.
    private func earBar(height: CGFloat, width: CGFloat) -> some View {
        // The island (or notch) is about 126 pt wide, centred; keep 10 pt clear of it.
        let earWidth = max(60, (width - 126) / 2 - 10)
        // The screen's corner radius eats into the ears near the edge.
        let edge: CGFloat = 16
        return HStack(spacing: 0) {
            HStack(spacing: 8) {
                closeButton
                statusDot
                carrierBadge
                Spacer(minLength: 0)
            }
            .frame(width: earWidth - edge, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                titleText
                Spacer(minLength: 0)
                predictionMenu
            }
            .frame(width: earWidth - edge, alignment: .leading)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, edge)
        // Centre on the island, which sits a little above the middle of the band.
        .padding(.bottom, max(0, height - 60))
        .frame(height: height)
        .background(Color.black)
    }

    /// "No contact for 12 s" over the top of the terminal while the link is stalled.
    /// Doesn't take touches: the terminal underneath stays usable.
    @ViewBuilder private var linkBanner: some View {
        if let since = session.stalledSince, session.state == .running {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(LinkHealth.bannerText(stalledSince: since, now: context.date), systemImage: "wifi.exclamationmark")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(LinkHealth.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color(white: 0.1).opacity(0.92)))
                    .overlay(Capsule().stroke(LinkHealth.tint.opacity(0.35)))
            }
            .padding(.top, 6)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .running: return session.stalledSince == nil ? .green : .orange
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

enum LinkHealth {
    static let tint = Color(red: 1, green: 0.78, blue: 0.4)

    /// "No contact for 12 s", "No contact for 2 min 05 s", "No contact for 1 h 03 min".
    static func bannerText(stalledSince since: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        let duration: String
        if seconds < 60 {
            duration = "\(seconds) s"
        } else if seconds < 3600 {
            duration = String(format: "%d min %02d s", seconds / 60, seconds % 60)
        } else {
            duration = String(format: "%d h %02d min", seconds / 3600, (seconds % 3600) / 60)
        }
        return "No contact for " + duration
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
