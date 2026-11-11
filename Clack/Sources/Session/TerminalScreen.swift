import SwiftUI

/// The terminal: full screen, a quiet session bar, and cards for connecting and for
/// a session that ended. Knows only `TerminalSession` (and through it
/// `TerminalTransport`), never SSH, so any transport can be dropped in.
struct TerminalScreen: View {
    @ObservedObject var session: TerminalSession
    /// Shown in the bar: "ssh", "mosh", "demo".
    var carrierLabel: String?
    /// user@host:port, under the title on the cards.
    var endpoint: String? = nil
    /// Connect steps, when the session's factory reports them.
    var progress: ConnectProgress? = nil
    /// False while something modal (e.g. a host key question) is over the terminal.
    var inputEnabled = true
    var onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var wantsKeyboard: Bool {
        guard inputEnabled else { return false }
        if case .ended = session.state { return false }
        return true
    }

    private var health: LinkHealth.State {
        switch session.state {
        case .idle, .connecting: return .connecting
        case .running: return session.stalledSince == nil ? .live : .stalled
        case .ended(let failure): return failure == nil ? .ended : .failed
        }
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
        .animation(Motion.animation(reduceMotion: reduceMotion), value: session.state)
    }

    // MARK: Bar

    private var closeButton: some View {
        Button {
            session.disconnect()
            onClose()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Palette.current.textSecondary.color)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Palette.current.surface.color))
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Close session")
    }

    private var healthGlyph: some View {
        LinkHealthGlyph(state: health)
    }

    private var titleText: some View {
        Text(session.title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Palette.current.text.color)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder private var carrierBadge: some View {
        if let carrierLabel {
            CarrierBadge(label: carrierLabel)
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
                    .foregroundStyle(session.predictionMode == .never ? Palette.current.textTertiary.color
                                                                      : Palette.current.textSecondary.color)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Predictive echo: " + session.predictionMode.title)
        }
    }

    /// Landscape (and phones without a notch): one slim row above the terminal.
    private var bar: some View {
        HStack(spacing: Space.s) {
            closeButton
            healthGlyph
            titleText
            carrierBadge
            Spacer(minLength: 0)
            predictionMenu
        }
        .padding(.horizontal, 4)
        .frame(height: 32)
        // The bar has a fixed height (and in portrait, the space beside the island).
        .dynamicTypeSize(...DynamicTypeSize.large)
        .background(Color.black.ignoresSafeArea(edges: [.top, .horizontal]))
    }

    /// Portrait with a notch / island: close, health and carrier left of the island,
    /// the title right of it.
    private func earBar(height: CGFloat, width: CGFloat) -> some View {
        // The island (or notch) is about 126 pt wide, centred; keep 10 pt clear of it.
        let earWidth = max(60, (width - 126) / 2 - 10)
        // The screen's corner radius eats into the ears near the edge.
        let edge: CGFloat = 14
        return HStack(spacing: 0) {
            HStack(spacing: 6) {
                closeButton
                healthGlyph
                carrierBadge
                Spacer(minLength: 0)
            }
            .frame(width: earWidth - edge, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                titleText
                Spacer(minLength: 0)
                predictionMenu
            }
            .padding(.leading, Space.xs)
            .frame(width: earWidth - edge, alignment: .leading)
        }
        .padding(.horizontal, edge)
        // Centre on the island, which sits a little above the middle of the band.
        .padding(.bottom, max(0, height - 60))
        .frame(height: height)
        .background(Color.black)
        .dynamicTypeSize(...DynamicTypeSize.large)
    }

    /// "No contact for 12 s" over the top of the terminal while the link is stalled.
    /// Doesn't take touches: the terminal underneath stays usable.
    @ViewBuilder private var linkBanner: some View {
        if let since = session.stalledSince, session.state == .running {
            let p = Palette.current
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(LinkHealth.bannerText(stalledSince: since, now: context.date), systemImage: "wifi.exclamationmark")
                    .font(Typeface.mono(12, .medium, relativeTo: .caption))
                    .foregroundStyle(p.stalled.color)
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(p.surface.color))
                    .overlay(Capsule().strokeBorder(p.stalled.color.opacity(0.45), lineWidth: 1))
            }
            .padding(.top, Space.s)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    @ViewBuilder private var overlay: some View {
        switch session.state {
        case .idle, .running:
            EmptyView()
        case .connecting where inputEnabled:
            if let progress {
                ConnectingCard(title: session.title, endpoint: endpoint, carrier: carrierLabel ?? "ssh",
                               progress: progress, cancel: {
                                   session.disconnect()
                                   onClose()
                               })
                .transition(.opacity)
            }
        case .connecting:
            EmptyView()
        case .ended(let failure):
            EndedCard(title: session.title, endpoint: endpoint, failure: failure,
                      ran: session.lastRunDuration,
                      reconnect: { session.reconnect() }, back: onClose)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

enum LinkHealth {
    /// What the bar's glyph shows. Each state has its own shape, not only its colour.
    enum State: Equatable {
        case connecting, live, stalled, ended, failed

        var spoken: String {
            switch self {
            case .connecting: return "Connecting"
            case .live: return "Link live"
            case .stalled: return "Link stalled"
            case .ended: return "Session ended"
            case .failed: return "Connection failed"
            }
        }
    }

    /// "No contact for 12 s", "No contact for 2 min 05 s", "No contact for 1 h 03 min".
    static func bannerText(stalledSince since: Date, now: Date) -> String {
        "No contact for " + duration(max(0, Int(now.timeIntervalSince(since))))
    }

    /// "40 s", "2 min 05 s", "1 h 03 min".
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return String(format: "%d min %02d s", seconds / 60, seconds % 60) }
        return String(format: "%d h %02d min", seconds / 3600, (seconds % 3600) / 60)
    }
}

/// The session bar's link health: a filled dot (live), a dashed ring (connecting), a
/// triangle (stalled), a square (ended), a cross (failed).
struct LinkHealthGlyph: View {
    let state: LinkHealth.State

    var body: some View {
        let p = Palette.current
        Group {
            switch state {
            case .live:
                Circle().fill(p.live.color).frame(width: 8, height: 8)
            case .connecting:
                Circle().strokeBorder(p.textSecondary.color, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                    .frame(width: 10, height: 10)
            case .stalled:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(p.stalled.color)
            case .ended:
                RoundedRectangle(cornerRadius: 1.5).fill(p.textTertiary.color).frame(width: 8, height: 8)
            case .failed:
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(p.error.color)
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityElement()
        .accessibilityLabel(state.spoken)
    }
}

/// While connecting: where the attempt is, instead of a blank terminal.
private struct ConnectingCard: View {
    let title: String
    let endpoint: String?
    let carrier: String
    @ObservedObject var progress: ConnectProgress
    let cancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let p = Palette.current
        VStack(alignment: .leading, spacing: Space.l) {
            CardTitle(title: title, endpoint: endpoint, carrier: carrier)
            VStack(alignment: .leading, spacing: Space.m) {
                ForEach(ConnectStep.allCases, id: \.self) { step in
                    stepRow(step)
                }
            }
            .accessibilityElement(children: .combine)
            Button(action: cancel) { Text("Cancel").frame(maxWidth: .infinity) }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        }
        .padding(Space.xl)
        .frame(maxWidth: 400)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.gutter)
    }

    private func stepRow(_ step: ConnectStep) -> some View {
        let p = Palette.current
        let done = step < progress.step
        let active = step == progress.step
        return HStack(spacing: Space.m) {
            ZStack {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(p.live.color)
                } else if active {
                    if reduceMotion {
                        Image(systemName: "circle.inset.filled").foregroundStyle(p.accent.color)
                    } else {
                        ProgressView().controlSize(.small).tint(p.accent.color)
                    }
                } else {
                    Image(systemName: "circle").foregroundStyle(p.stroke.color)
                }
            }
            .font(.body)
            .frame(width: 22, height: 22)
            Text(step.title(carrier: carrier))
                .font(.subheadline.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? p.text.color : done ? p.textSecondary.color : p.textTertiary.color)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.title(carrier: carrier) + (done ? ", done" : active ? ", in progress" : ", waiting"))
    }
}

/// Host name, endpoint and carrier at the top of the session cards.
private struct CardTitle: View {
    let title: String
    let endpoint: String?
    let carrier: String

    var body: some View {
        let p = Palette.current
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(p.text.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                CarrierBadge(label: carrier)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            }
            if let endpoint {
                Text(endpoint)
                    .font(Typeface.mono(13, relativeTo: .footnote))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// The session is over: why, for how long it ran, and the two ways on.
private struct EndedCard: View {
    let title: String
    let endpoint: String?
    let failure: String?
    let ran: TimeInterval?
    let reconnect: () -> Void
    let back: () -> Void

    private var endedTitle: some View {
        let p = Palette.current
        return Label {
            Text(failure == nil ? "Session ended" : "Connection failed")
        } icon: {
            if failure == nil {
                RoundedRectangle(cornerRadius: 2).fill(p.textSecondary.color).frame(width: 11, height: 11)
            } else {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(p.error.color)
            }
        }
        .font(.headline)
        .foregroundStyle(failure == nil ? p.text.color : p.error.color)
    }

    @ViewBuilder private var ranText: some View {
        if let ran, ran > 0 {
            Text("ran " + LinkHealth.duration(Int(ran)))
                .font(Typeface.mono(12, relativeTo: .caption))
                .foregroundStyle(Palette.current.textTertiary.color)
        }
    }

    var body: some View {
        let p = Palette.current
        // At the bottom, lightly dimmed, so the session's last output stays readable.
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)
            VStack(alignment: .leading, spacing: Space.l) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) { endedTitle; Spacer(minLength: 0); ranText }
                    VStack(alignment: .leading, spacing: Space.xs) { endedTitle; ranText }
                }
                Text(endpoint.map { title + "  ·  " + $0 } ?? title)
                    .font(Typeface.mono(13, relativeTo: .footnote))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let failure {
                    Text(failure)
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.text.color)
                        .lineLimit(10)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.m)
                        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color))
                }
                AdaptiveStack {
                    Button(action: back) {
                        Label("Hosts", systemImage: "chevron.left").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary))
                    Button(action: reconnect) {
                        Label("Reconnect", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .primary))
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: 440)
            .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.gutter)
        }
    }
}
