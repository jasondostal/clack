import SwiftUI

// The session menu: the session chip in the bar opens it over the terminal, from the
// bottom like the snippets panel, with an X to close (no resident sheet). It lists every
// open session (tap one to switch), and holds what concerns this one: back to the hosts
// (it keeps running), Files, a second session to the same host, and End session.

/// A numbered badge for sessions waiting for the user: the number is the "word" that goes
/// with the colour.
struct AttentionBadge: View {
    let count: Int
    @Environment(\.palette) private var p

    var body: some View {
        Text("\(count)")
            .font(Typeface.mono(10, .bold, relativeTo: .caption2))
            .monospacedDigit()
            .foregroundStyle(p.onAccent.color)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(p.accent.color))
            .accessibilityHidden(true)
    }
}

/// The symbol that goes with what a session is waiting for.
extension SessionAttention {
    var symbol: String {
        switch self {
        case .bell: return "bell.fill"
        case .ended: return "stop.circle"
        case .signIn: return "key.fill"
        case .hostKey: return "exclamationmark.shield.fill"
        case .agentSign: return AgentGlyph.symbol
        }
    }
}

struct SessionMenuOverlay: View {
    @ObservedObject var menu: SessionMenu
    @ObservedObject var manager: SessionManager
    let current: SessionController
    /// nil: Files isn't offered now (not connected).
    let files: (() -> Void)?
    /// nil: this session's host has no port forwards running.
    var forwards: (() -> Void)? = nil
    /// Find in this session's scrollback (Find/).
    var find: (() -> Void)? = nil
    let end: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        GeometryReader { geometry in
            let compact = verticalSizeClass == .compact
            ZStack(alignment: .bottom) {
                if menu.isOpen {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture { menu.close() }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    SessionMenuPanel(menu: menu, manager: manager, current: current, files: files,
                                     forwards: forwards, find: find, end: end,
                                     compact: compact,
                                     listHeight: min(340, max(112, geometry.size.height - (compact ? 150 : 300))))
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .animation(Motion.animation(reduceMotion: reduceMotion), value: menu.isOpen)
    }
}

private struct SessionMenuPanel: View {
    @ObservedObject var menu: SessionMenu
    @ObservedObject var manager: SessionManager
    let current: SessionController
    let files: (() -> Void)?
    var forwards: (() -> Void)? = nil
    var find: (() -> Void)? = nil
    let end: () -> Void
    /// Landscape: the actions in one row, so the list keeps its room.
    var compact = false
    let listHeight: CGFloat
    @Environment(\.palette) private var p
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var titleFocused: Bool
    @State private var rowsHeight: CGFloat = 0

    private var isFull: Bool { manager.sessions.count >= SessionManager.limit }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.layoutPriority(2)
            list.layoutPriority(1)
            ViewThatFits(in: .vertical) {
                actions.fixedSize(horizontal: false, vertical: true)
                ScrollView { actions }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(maxWidth: compact ? 780 : 520)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.s)
        .padding(.bottom, Space.s)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { menu.close() }
        .onAppear { titleFocused = true }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var header: some View {
        HStack(spacing: Space.xs) {
            CloseButton(label: "Close session menu") { menu.close() }
            VStack(alignment: .leading, spacing: 0) {
                Text("Sessions")
                    .font(.headline)
                    .foregroundStyle(p.text.color)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text("\(manager.sessions.count) of \(SessionManager.limit) open")
                    .font(Typeface.mono(11, relativeTo: .caption2))
                    .foregroundStyle(p.textTertiary.color)
            }
            Spacer(minLength: Space.s)
            Button {
                menu.close(keyboardBack: false)
                manager.leave()
            } label: {
                Label("Hosts", systemImage: "chevron.left")
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
            .accessibilityHint("Goes back to your hosts. This session keeps running.")
        }
        .padding(.leading, Space.xs)
        .padding(.trailing, Space.m)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.xs)
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(manager.summaries.enumerated()), id: \.element.id) { index, summary in
                    if index > 0 { CardDivider() }
                    SessionMenuRow(summary: summary) {
                        menu.close(keyboardBack: false)
                        manager.show(summary.id)
                    }
                }
            }
            .background(GeometryReader { geometry in
                Color.clear.preference(key: MenuRowsHeightKey.self, value: geometry.size.height)
            })
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(listHeight, max(rowsHeight, 52)))
        .onPreferenceChange(MenuRowsHeightKey.self) { rowsHeight = $0 }
        .overlay(alignment: .top) { Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1) }
    }

    private var filesButton: some View {
        Button { files?() } label: {
            Label("Files", systemImage: "folder").frame(maxWidth: .infinity)
        }
        .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        .disabled(files == nil)
        .accessibilityHint("Browses the files on \(current.title)")
    }

    @ViewBuilder private var findButton: some View {
        if let find {
            Button(action: find) {
                Label("Find", systemImage: "magnifyingglass").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
            .accessibilityHint("Finds text in this session's scrollback")
        }
    }

    /// Shown only while this host's port forwards are running.
    @ViewBuilder private var forwardsButton: some View {
        if let forwards {
            Button(action: forwards) {
                Label("Port forwards", systemImage: "arrow.left.arrow.right").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
            .accessibilityHint("Shows the port forwards running for \(current.title)")
        }
    }

    private var newSessionButton: some View {
        Button {
            menu.close(keyboardBack: false)
            manager.open(current.target.freshLogin, newSession: true)
        } label: {
            Label("New session", systemImage: "plus.square.on.square").frame(maxWidth: .infinity)
        }
        .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
        .disabled(isFull)
        .accessibilityHint("Opens another session to the same host")
    }

    private var endButton: some View {
        Button(action: end) {
            Label(SessionManager.isLive(current) ? "End session" : "Close session", systemImage: "stop.circle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(KeycapButtonStyle(kind: .destructive, compact: true))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !compact && manager.sessions.count > 1 {
                Text(current.title)
                    .font(Typeface.mono(12, .semibold, relativeTo: .caption))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel("This session, \(current.title)")
            }
            if compact && !typeSize.isAccessibilitySize {
                HStack(spacing: Space.s) { findButton; filesButton; forwardsButton; newSessionButton; endButton }
            } else {
                AdaptiveStack(spacing: Space.s) { findButton; filesButton }
                AdaptiveStack(spacing: Space.s) { newSessionButton; forwardsButton }
                endButton
            }
            if isFull {
                Text(SessionManager.fullMessage)
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, compact ? Space.s : Space.m)
        .padding(.bottom, compact ? Space.m : Space.l)
    }
}

/// One open session in the menu: health, name, carrier, where it stands. Tap switches.
private struct SessionMenuRow: View {
    let summary: OpenSessionSummary
    let select: () -> Void
    @Environment(\.palette) private var p

    private var statusColor: Color {
        if let attention = summary.attention, attention.isQuestion { return p.accent.color }
        return p.textSecondary.color
    }

    var body: some View {
        Button(action: select) {
            HStack(spacing: Space.m) {
                LinkHealthGlyph(state: summary.health)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.s) {
                        Text(summary.title)
                            .font(Typeface.mono(15, .medium, relativeTo: .body))
                            .foregroundStyle(p.text.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CarrierBadge(label: summary.carrier)
                        if summary.forwardsAgent { AgentGlyph() }
                    }
                    HStack(spacing: 5) {
                        if let attention = summary.attention {
                            Image(systemName: attention.symbol)
                                .imageScale(.small)
                        }
                        Text(summary.isOnScreen ? "On screen · " + summary.status : summary.status)
                            .lineLimit(1)
                    }
                    .font(.footnote)
                    .foregroundStyle(statusColor)
                }
                Spacer(minLength: 0)
                if summary.isOnScreen {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(p.accent.color)
                } else if summary.attention != nil {
                    Circle().fill(p.accent.color).frame(width: 8, height: 8)
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            .frame(minHeight: 56)
            .background(summary.isOnScreen ? p.raised.color.opacity(0.6) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(summary.title), over \(summary.carrier)\(summary.forwardsAgent ? ", forwarding your keys" : ""), \(summary.status)")
        .accessibilityHint(summary.isOnScreen ? "On screen now" : "Switches to this session")
        .accessibilityAddTraits(summary.isOnScreen ? [.isButton, .isSelected] : .isButton)
    }
}

private struct MenuRowsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension SessionTarget {
    /// The same host as a fresh login (a resumed session's host, logged in to anew).
    var freshLogin: SessionTarget {
        switch self {
        case .resumed(let record): return record.isSavedHost ? .host(record.host) : .quick(record.host)
        default: return self
        }
    }
}
