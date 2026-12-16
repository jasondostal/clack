import SwiftUI

/// The hosts screen's open sessions: a row of cards under the header (stacked at
/// accessibility sizes), each with the session's health, name, carrier, the last lines
/// of its screen and where it stands. Tap one to go back to it; its X ends it (asking
/// first while it is live).
struct OpenSessionsStrip: View {
    @ObservedObject var manager: SessionManager
    let open: (UUID) -> Void
    let end: (SessionController) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    var body: some View {
        if !manager.sessions.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    SectionLabel("Open sessions")
                    Text("\(manager.sessions.count)")
                        .font(Typeface.mono(11, .semibold, relativeTo: .caption))
                        .foregroundStyle(p.textTertiary.color)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, Space.gutter)
                if typeSize.isAccessibilitySize {
                    VStack(spacing: Space.s) {
                        ForEach(manager.sessions) { controller in
                            card(controller).frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.horizontal, Space.gutter)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.s) {
                            ForEach(manager.sessions) { controller in
                                card(controller).frame(width: 232)
                            }
                        }
                        .padding(.horizontal, Space.gutter)
                    }
                    .scrollClipDisabled()
                }
            }
            .padding(.bottom, Space.m)
        }
    }

    private func card(_ controller: SessionController) -> some View {
        OpenSessionCard(summary: manager.summary(controller), terminal: controller.terminal,
                        paused: manager.visibleID != nil,
                        open: { open(controller.id) }, end: { end(controller) })
    }
}

/// One open session on the hosts screen.
struct OpenSessionCard: View {
    let summary: OpenSessionSummary
    let terminal: TerminalHost
    /// True while a session is on screen over the hosts list (no preview refresh).
    let paused: Bool
    let open: () -> Void
    let end: () -> Void
    /// The preview's lines, read again every couple of seconds while the hosts screen is up.
    @State private var lines: [String] = []
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    private var needsYou: Bool { summary.attention?.isQuestion == true }

    private func refreshPreview() async {
        while !Task.isCancelled {
            let latest = terminal.previewLines(typeSize.isAccessibilitySize ? 2 : 3)
            if latest != lines { lines = latest }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(alignment: .center, spacing: Space.s) {
                    LinkHealthGlyph(state: summary.health)
                    Text(summary.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        .truncationMode(.middle)
                    // At accessibility sizes the badge would squeeze the name to a few letters.
                    if !typeSize.isAccessibilitySize { CarrierBadge(label: summary.carrier) }
                    Spacer(minLength: Space.xl)
                }
                preview
                HStack(spacing: 5) {
                    if let attention = summary.attention {
                        Image(systemName: attention.symbol).imageScale(.small)
                    }
                    Text(summary.status)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                }
                .font(.footnote.weight(needsYou ? .semibold : .regular))
                .foregroundStyle(needsYou ? p.accent.color : p.textSecondary.color)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(needsYou ? p.accent.color.opacity(0.8) : Color.clear, lineWidth: 1.5))
        .overlay(alignment: .topTrailing) {
            Button(action: end) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(p.textSecondary.color)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(p.raised.color))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(summary.isLive ? (summary.carrier == "rex" ? "Detach from \(summary.title)" : "End \(summary.title)") : "Close \(summary.title)")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open session, \(summary.title), over \(summary.carrier), \(summary.status)")
        .accessibilityHint("Returns to this session")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityAction(named: summary.closeLabel, end)
    }

    /// The last lines of its screen, in the terminal's colours, refreshed every few
    /// seconds while the hosts screen is up.
    private var preview: some View {
        Group {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array((lines.isEmpty ? [" "] : lines).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line.isEmpty ? " " : line)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.custom(Typeface.monoName(.regular), fixedSize: 10))
            .foregroundStyle(p.terminal.foreground.color.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.s)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                .fill(p.terminal.background.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                .strokeBorder(p.stroke.color.opacity(0.7), lineWidth: 1))
            .accessibilityHidden(true)
        }
        // Not while a session is on screen over the hosts list.
        .task(id: paused) {
            guard !paused else { return }
            await refreshPreview()
        }
    }
}

/// The "open" pill on a host card whose host has a session open.
struct OpenSessionPill: View {
    let summary: OpenSessionSummary
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 4) {
            LinkHealthGlyph(state: summary.health)
                .scaleEffect(0.85)
                .frame(width: 12, height: 12)
            Text(summary.attention?.isQuestion == true ? "Needs you" : summary.isLive ? "Open" : "Ended")
                .font(Typeface.mono(10, .bold, relativeTo: .caption2))
                .tracking(0.6)
                .textCase(.uppercase)
        }
        .foregroundStyle(summary.attention?.isQuestion == true ? p.accent.color : p.textSecondary.color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(p.canvas.color))
        .overlay(Capsule().strokeBorder(summary.isLive ? p.live.color.opacity(0.55) : p.stroke.color, lineWidth: 1))
        .fixedSize()
        .accessibilityHidden(true)
    }
}
