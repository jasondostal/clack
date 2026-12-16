import ClackRex
import SwiftUI

/// The terminal: full screen, a quiet session bar, and cards for connecting and for
/// a session that ended. Knows only `TerminalSession` (and through it
/// `TerminalTransport`), never SSH, so any transport can be dropped in.
struct TerminalScreen: View {
    @ObservedObject var session: TerminalSession
    /// The session's terminal view and its controls (kept while the session is open).
    let terminal: TerminalHost
    /// The terminal's handle (paste, links, the pinch readout, keyboard): `terminal.controls`.
    /// Find and remote copy are `terminal.find` and `terminal.remoteCopy`.
    @ObservedObject var controls: TerminalControls
    /// Shown in the bar: "ssh", "mosh", "rex", "demo".
    var carrierLabel: String?
    /// user@host:port, under the title on the cards.
    var endpoint: String? = nil
    /// Connect steps, when the session's factory reports them.
    var progress: ConnectProgress? = nil
    var rex: RexPrompter? = nil
    private var lastPane: RexPane? { rex?.previous }
    /// False while something modal (e.g. a host key question) is over the terminal.
    var inputEnabled = true
    /// The buttons of the card shown when a suspended session can't be resumed.
    var resumeActions: ResumeActions? = nil
    /// Why the session ended, when it wasn't the server or the network (the ended card).
    var endedNote: EndedNote? = nil
    /// Other open sessions waiting for the user (a badge on the session chip).
    var othersNeedingAttention = 0
    /// The session chip (left of the bar): opens the session menu.
    var onMenu: () -> Void = {}
    /// Return to Hosts without ending the session.
    var onHosts: (() -> Void)? = nil
    /// Browse other Rex panes while this terminal stays connected.
    var onRexPanes: (() -> Void)? = nil
    /// Opens Files for this session, given the terminal's working directory (OSC 7).
    /// nil: no Files key.
    var onFiles: ((_ workingDirectory: String?) -> Void)? = nil
    /// A swipe along the bar: the next (true) or previous open session.
    var onSwipe: ((_ forward: Bool) -> Void)? = nil
    /// A separate shell to diagnose Rex startup. Never run a remote command.
    var openSSH: (() -> Void)? = nil
    /// The session is over and the user is done with it (Cancel while connecting, Close
    /// on the ended card).
    var onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var snippetPicker = SnippetPicker()
    /// Paste or link waiting for an answer.
    @State private var confirmation: ConfirmationRequest?

    /// The key row's layout: the hide-keyboard key in the session bar (44 pt keys in
    /// portrait on a 440 pt phone), or in the row (40 pt keys). See KeyRowVariant.
    private var hideKeyInRow: Bool { KeyRowVariant.current == .hideKeyInRow }

    private var wantsKeyboard: Bool {
        guard inputEnabled, controls.composition == nil else { return false }
        if case .ended = session.state { return false }
        return true
    }

    private var health: LinkHealth.State { LinkHealth.state(of: session) }

    private var displayTitle: String {
        (session.rexPane ?? lastPane)?.chipTitle(host: session.title) ?? session.title
    }

    private var retryDraft: ((String) -> Void)? {
        guard let rex, let lastPane, RexLocation(lastPane) != nil else { return nil }
        return { text in rex.keepForRetry(text) }
    }

    private func editorDismissed() {
        let returnFocus = controls.keyboardLent
        controls.keyboardLent = false
        if rex?.retryingDraft == true {
            session.reconnect()
        } else if returnFocus, session.state == .running {
            controls.restoreKeyboard()
        }
    }

    private func recoverDraft(_ state: TerminalSession.State) {
        guard let rex, rex.retryingDraft else { return }
        switch state {
        case .running, .ended:
            controls.composition = rex.recoverDraft(for: session.rexPane ?? lastPane)
        default: break
        }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                bar(width: geometry.size.width, compact: geometry.size.height < 360 && geometry.size.width > 520)
                TerminalViewRepresentable(host: terminal, wantsKeyboard: wantsKeyboard, hideKeyInRow: hideKeyInRow)
                    .padding(.horizontal, 3)
                    .overlay(alignment: .top) { linkBanner }
                    .overlay(alignment: .top) { reconnectingBanner }
                    .overlay(alignment: .top) { sizeReadout }
                    .overlay(alignment: .top) { RemoteCopyToastView(controller: terminal.remoteCopy) }
                    .overlay { overlay }
                // Find (Find/FindBar.swift): where the key row was, while open.
                FindBarSlot(find: terminal.find, isMosh: carrierLabel == "mosh")
            }
        }
        .background(p.terminal.background.color.ignoresSafeArea())
        .statusBarHidden(verticalSizeClass == .compact)
        .persistentSystemOverlays(.hidden)
        .animation(Motion.animation(reduceMotion: reduceMotion), value: session.state)
        .confirmationPanel($confirmation)
        .sheet(item: $controls.composition, onDismiss: editorDismissed) { draft in
            TerminalComposer(draft: draft, title: displayTitle, session: session, controls: controls,
                             retry: retryDraft)
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        .onReceive(session.$state, perform: recoverDraft)
        .linkCard($controls.pendingLink) { [remoteCopy = terminal.remoteCopy] _ in remoteCopy.linkCopied() }
        .snippetPanel(snippetPicker, controls: controls, session: session)
        .findDebugState(terminal.find, session: session)
        .onReceive(controls.$pendingPaste) { text in
            guard let text else { return }
            confirmation = pasteConfirmation(text)
        }
        .onChange(of: confirmation?.id) { _, id in
            if id == nil {
                controls.pendingPaste = nil
            }
        }
    }

    // MARK: Paste and links

    private func pasteConfirmation(_ text: String) -> ConfirmationRequest {
        PasteGuard.confirmation(text, bracketed: controls.bracketedPaste, edit: { [controls] in
            controls.keyboardLent = controls.view?.isFirstResponder == true
            controls.composition = TerminalComposition(text: text)
        }, confirm: { [controls, session] in
            if session.state == .running { controls.sendPaste(text) }
        })
    }

    /// "15 pt · 80 × 24" while pinching, then gone.
    @ViewBuilder private var sizeReadout: some View {
        if let readout = controls.readout {
            HStack(spacing: Space.s) {
                Image(systemName: "textformat.size")
                    .foregroundStyle(p.accent.color)
                Text("\(Int(readout.size)) pt")
                    .foregroundStyle(p.text.color)
                Text("\(readout.cols) × \(readout.rows)")
                    .foregroundStyle(p.textSecondary.color)
            }
            .font(Typeface.mono(14, .semibold, relativeTo: .subheadline))
            .monospacedDigit()
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            .background(Capsule().fill(p.surface.color))
            .overlay(Capsule().strokeBorder(p.stroke.color, lineWidth: 1))
            .padding(.top, Space.xl)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityHidden(true)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }

    // MARK: Bar

    /// Keep both the local host and the pane legible beside the picker key.
    /// In portrait they can fit on two lines within the existing bar height.
    @ViewBuilder private var chipName: some View {
        if onRexPanes != nil, let detail = session.rexPane?.chipDetail(host: session.title) {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: displayTitle).fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: session.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(p.textSecondary.color)
                    Text(verbatim: detail)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.85)
                }
            }
        } else {
            Text(verbatim: displayTitle)
        }
    }

    /// The session chip: link health, the session's name (truncating) and a chevron, on a
    /// raised capsule; a numbered badge when other sessions need the user. Opens the
    /// session menu (switch, hosts, Files, new session, end).
    private var sessionChip: some View {
        Button(action: onMenu) {
            HStack(spacing: onRexPanes == nil ? 5 : 4) {
                LinkHealthGlyph(state: health)
                    .fixedSize()
                chipName
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.text.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize()
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(height: onRexPanes == nil ? 28 : 34)
            .background(Capsule().fill(p.surface.color))
            .overlay(Capsule().strokeBorder(p.stroke.color, lineWidth: 1))
            // On the corner, like a notification badge, so the name keeps its room.
            .overlay(alignment: .topTrailing) {
                if othersNeedingAttention > 0 {
                    AttentionBadge(count: othersNeedingAttention)
                        .fixedSize()
                        .offset(x: 5, y: -4)
                }
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityLabel(chipLabel)
        .accessibilityIdentifier("session-chip")
        .accessibilityHint("Switch sessions, go back to your hosts, Files, or end this session")
        .accessibilityAddTraits(.isButton)
    }

    /// A labelled key occupies the old carrier badge's place even when
    /// the name is long. The whole key is a target, including its padding.
    private func rexPanesKey(width: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                if width >= 460 {
                    Image(systemName: "rectangle.split.2x2")
                }
                Text(width < 390 ? "Panes" : "Rex panes")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(p.accent.color)
            .padding(.horizontal, Space.s)
            .frame(minWidth: 44, minHeight: 28)
            .background(Capsule().fill(p.accent.color.opacity(0.12)))
            .fixedSize()
            .frame(height: verticalSizeClass == .compact ? 40 : 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .disabled(!inputEnabled)
        .accessibilityHidden(!inputEnabled)
        .accessibilityIdentifier("rex-panes")
        .accessibilityLabel("Rex panes")
        .accessibilityHint("Choose a session or preview a pane on \(session.title). This pane stays connected.")
    }

    private var chipLabel: String {
        var label = session.title + ", " + health.spoken
        if let carrierLabel { label += ", over " + carrierLabel }
        if let pane = session.rexPane ?? lastPane { label += ", " + pane.breadcrumb }
        if let report = session.rexStatus { label += ", " + report.summary }
        if othersNeedingAttention > 0 {
            label += othersNeedingAttention == 1 ? ", another session needs you"
                                                 : ", \(othersNeedingAttention) other sessions need you"
        }
        return label
    }

    /// The session keeps running while browsing hosts.
    @ViewBuilder private var hostsButton: some View {
        if let onHosts {
            Button(action: onHosts) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.textSecondary.color)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Hosts")
            .accessibilityHidden(!inputEnabled)
            .accessibilityHint("Goes back to your hosts. This session keeps running.")
        }
    }

    /// A swipe along the bar moves to the next or previous open session.
    private var barSwipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let dx = value.translation.width, dy = value.translation.height
                guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                onSwipe?(dx < 0)
            }
    }

    /// Paste from the clipboard (the system paste control: no "allow paste?" prompt).
    /// Several lines ask first.
    @ViewBuilder private func pasteButton(width: CGFloat = 40) -> some View {
        if session.state == .running {
            PasteKey(controls: controls, palette: p)
                .frame(width: min(32, width - 2), height: 32)
                .accessibilityLabel("Paste")
            .frame(width: width, height: 40)
        }
    }

    /// Opens the snippets panel (Snippets/SnippetPicker.swift).
    private func snippetsKey(width: CGFloat = 40) -> some View {
        SnippetsKey(picker: snippetPicker, visible: session.state == .running, width: width)
    }

    /// Shows or hides the keyboard (when the key row has no hide key).
    @ViewBuilder private func keyboardButton(width: CGFloat = 40) -> some View {
        if !hideKeyInRow && wantsKeyboard {
            Button { controls.toggleKeyboard() } label: {
                Image(systemName: controls.keyboardShown ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.textSecondary.color)
                    .frame(width: width, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(controls.keyboardShown ? "Hide keyboard" : "Show keyboard")
        }
    }

    /// Files for this host, over its own connection (see SessionFiles).
    @ViewBuilder private var filesButton: some View {
        if let onFiles {
            FilesKey(title: session.title) { onFiles(controls.workingDirectory) }
        }
    }

    @ViewBuilder private var carrierBadge: some View {
        if let carrierLabel, carrierLabel != "demo" {
            CarrierBadge(label: carrierLabel)
        }
    }

    /// Predicted echo: Adaptive / Always / Never, saved for the app and applied to the
    /// running session at once. Only when its transport offers predictions. The bolt
    /// shows what it is doing: struck through (off), outline (armed, nothing to
    /// predict), filled on a lit cap (predicted typing on screen now or just now).
    @ViewBuilder private func predictionMenu(width: CGFloat = 40) -> some View {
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
                Text("Now: " + session.predictionActivity.spoken)
            } label: {
                PredictionGlyph(state: session.predictionActivity)
                    .frame(width: width, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Predictive echo, " + session.predictionMode.title)
            .accessibilityValue(session.predictionActivity.spoken)
        }
    }

    /// Keep the tools clear of the camera cutout. The session menu also offers
    /// Files on very narrow screens where the host name needs that space.
    private func bar(width: CGFloat, compact: Bool) -> some View {
        HStack(spacing: 0) {
            hostsButton
            if let onRexPanes {
                HStack(spacing: Space.s) {
                    sessionChip
                    rexPanesKey(width: width, action: onRexPanes)
                }
            } else {
                // Show the carrier when it fits beside the name and tools.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.s) {
                        sessionChip.fixedSize(horizontal: true, vertical: false)
                        carrierBadge.accessibilityHidden(true)
                    }
                    sessionChip
                }
            }
            Spacer(minLength: Space.xs)
            if width >= 370 || !session.offersPredictions { filesButton }
            snippetsKey()
            pasteButton()
            keyboardButton()
            predictionMenu()
        }
        .padding(.trailing, Space.xs)
        .frame(height: compact ? 40 : 44)
        // Keep empty space swipeable without assigning the entire toolbar
        // as the accessibility frame of every button in it.
        .background { Color.clear.contentShape(Rectangle()) }
        .simultaneousGesture(barSwipe)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .background(p.terminal.background.color.ignoresSafeArea(edges: [.top, .horizontal]))
    }

    /// "No contact for 12 s" over the top of the terminal while the link is stalled.
    /// Doesn't take touches: the terminal underneath stays usable.
    @ViewBuilder private var linkBanner: some View {
        if let since = session.stalledSince, session.state == .running {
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

    /// "Reconnecting · away 3 min" over the session's last screen while it resumes, in the
    /// stalled banner's colours: the screen is real but not live yet. No touches taken.
    @ViewBuilder private var reconnectingBanner: some View {
        if session.state == .resuming || session.state == .suspended {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(LinkHealth.reconnectingText(suspendedSince: session.suspendedSince, now: context.date),
                      systemImage: "arrow.triangle.2.circlepath")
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
        case .idle, .running, .suspended, .resuming:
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
        case .ended where session.resumeIssue != nil && resumeActions != nil:
            if let issue = session.resumeIssue, let actions = resumeActions {
                ResumeIssueCard(title: session.title, endpoint: endpoint, issue: issue,
                                retry: actions.retry, startFresh: actions.startFresh,
                                back: {
                                    // "Hosts" keeps a session that may still be there; one
                                    // that is gone has nothing left to keep.
                                    if issue.kind == .unreachable { actions.keepForLater() }
                                    onClose()
                                })
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        case .ended(let failure):
            EndedCard(title: displayTitle, endpoint: endpoint, failure: failure, note: endedNote,
                      ran: session.lastRunDuration, openSSH: session.rexUnavailable ? openSSH : nil,
                      reconnect: { session.reconnect() }, back: onClose)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

enum LinkHealth {
    /// The glyph for a session's state.
    @MainActor
    static func state(of session: TerminalSession) -> State {
        switch session.state {
        case .idle, .connecting: return .connecting
        case .running: return session.stalledSince == nil ? .live : .stalled
        case .suspended, .resuming: return .reconnecting
        case .ended(let failure): return failure == nil ? .ended : .failed
        }
    }

    /// What the bar's glyph shows. Each state has its own shape, not only its colour.
    enum State: Equatable {
        case connecting, live, stalled, reconnecting, ended, failed

        var spoken: String {
            switch self {
            case .connecting: return "Connecting"
            case .live: return "Link live"
            case .stalled: return "Link stalled"
            case .reconnecting: return "Reconnecting to the session"
            case .ended: return "Session ended"
            case .failed: return "Connection failed"
            }
        }
    }

    /// "No contact for 12 s", "No contact for 2 min 05 s", "No contact for 1 h 03 min".
    static func bannerText(stalledSince since: Date, now: Date) -> String {
        "No contact for " + duration(max(0, Int(now.timeIntervalSince(since))))
    }

    /// "Reconnecting", "Reconnecting · away 3 min", "Reconnecting · away 2 h 05 min".
    static func reconnectingText(suspendedSince since: Date?, now: Date) -> String {
        guard let since else { return "Reconnecting" }
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        if seconds < 60 { return "Reconnecting" }
        if seconds < 3600 { return "Reconnecting · away \(seconds / 60) min" }
        if seconds < 86_400 { return "Reconnecting · away " + duration(seconds) }
        return "Reconnecting · away \(seconds / 86_400) d"
    }

    /// "40 s", "2 min 05 s", "1 h 03 min".
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return String(format: "%d min %02d s", seconds / 60, seconds % 60) }
        return String(format: "%d h %02d min", seconds / 3600, (seconds % 3600) / 60)
    }
}

/// The session bar's link health: a filled dot (live), a dashed ring (connecting), a
/// triangle (stalled), circling arrows (reconnecting to a suspended session, in the
/// stalled colour), a square (ended), a cross (failed).
struct LinkHealthGlyph: View {
    let state: LinkHealth.State
    @Environment(\.palette) private var p

    var body: some View {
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
            case .reconnecting:
                Image(systemName: "arrow.triangle.2.circlepath")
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
    @Environment(\.palette) private var p

    var body: some View {
        // With the keyboard up in landscape or at larger text sizes, the
        // active step and Cancel must still fit above it.
        ViewThatFits(in: .vertical) {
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
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                stepRow(progress.step)
                Button("Cancel", action: cancel)
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                    .fixedSize()
            }
            .padding(Space.m)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .frame(maxWidth: 400)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.gutter)
    }

    private func stepRow(_ step: ConnectStep) -> some View {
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
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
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
    @Environment(\.palette) private var p

    var body: some View {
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

/// Why a session ended when it wasn't the server or the network saying so.
struct EndedNote: Equatable {
    var title: String
    var message: String
    var symbol: String

    static let rexDetached = EndedNote(
        title: "Detached in the background",
        message: "Clack disconnected when iOS paused the app. Rex keeps your shell running. Reconnect to return to the same pane if it’s available.",
        symbol: "moon.zzz")

    /// An SSH session closed by the app as iOS was about to suspend it.
    static let closedInBackground = EndedNote(
        title: "Closed in the background",
        message: "iOS pauses Clack soon after you switch away, and an SSH connection can't live through that, so Clack closed this one cleanly rather than leave it looking alive. Reconnect logs in again and runs the host's startup command, so tmux or screen picks up where you were. Mosh sessions survive this.",
        symbol: "moon.zzz")
}

/// The session is over: why, for how long it ran, and the two ways on (close it, or log
/// in again in the same terminal).
private struct EndedCard: View {
    @Environment(\.palette) private var p
    let title: String
    let endpoint: String?
    let failure: String?
    var note: EndedNote? = nil
    let ran: TimeInterval?
    let openSSH: (() -> Void)?
    let reconnect: () -> Void
    let back: () -> Void

    private var endedTitle: some View {
        Label {
            Text(note?.title ?? (openSSH != nil ? "Rex didn’t answer" : failure == nil ? "Session ended" : "Connection failed"))
        } icon: {
            if let note {
                Image(systemName: note.symbol).foregroundStyle(p.textSecondary.color)
            } else if failure == nil {
                RoundedRectangle(cornerRadius: 2).fill(p.textSecondary.color).frame(width: 11, height: 11)
            } else {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(p.error.color)
            }
        }
        .font(.headline)
        .foregroundStyle(failure == nil || note != nil ? p.text.color : p.error.color)
    }

    @ViewBuilder private var ranText: some View {
        if let ran, ran > 0 {
            Text("ran " + LinkHealth.duration(Int(ran)))
                .font(Typeface.mono(12, relativeTo: .caption))
                .foregroundStyle(p.textTertiary.color)
        }
    }

    var body: some View {
        // At the bottom, lightly dimmed, so the session's last output stays readable.
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)
            GeometryReader { geometry in
                ScrollView {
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
                        if let note {
                            Text(note.message)
                                .font(.footnote)
                                .foregroundStyle(p.text.color)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                                .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color))
                        } else if let failure {
                            Text(failure)
                                .font(Typeface.mono(13, relativeTo: .footnote))
                                .foregroundStyle(p.text.color)
                                .lineLimit(10)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                                .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color))
                        }
                        if let openSSH {
                            Button(action: openSSH) {
                                Label("Open SSH shell", systemImage: "terminal").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                            .accessibilityHint("Opens a separate shell without a startup command or forwarding")
                        }
                        AdaptiveStack {
                            // Close: the session is over, so it leaves the open sessions too.
                            Button(action: back) {
                                Label("Close", systemImage: "xmark").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(KeycapButtonStyle(kind: .secondary))
                            .accessibilityHint("Closes this ended session and goes back to your hosts")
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
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .bottom)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

/// A suspended session couldn't be resumed: what happened in plain words, and the ways
/// on. Unreachable: try again, start fresh, or back to the hosts (where it stays listed).
/// Gone: log in again, or back.
private struct ResumeIssueCard: View {
    @Environment(\.palette) private var p
    let title: String
    let endpoint: String?
    let issue: ResumeIssue
    let retry: () -> Void
    let startFresh: () -> Void
    let back: () -> Void

    private var unreachable: Bool { issue.kind == .unreachable }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)
            VStack(alignment: .leading, spacing: Space.l) {
                Label {
                    Text(issue.title)
                } icon: {
                    Image(systemName: unreachable ? "wifi.exclamationmark" : "xmark.octagon.fill")
                        .foregroundStyle(unreachable ? p.stalled.color : p.error.color)
                }
                .font(.headline)
                .foregroundStyle(unreachable ? p.text.color : p.error.color)
                Text(endpoint.map { title + "  ·  " + $0 } ?? title)
                    .font(Typeface.mono(13, relativeTo: .footnote))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(issue.message)
                    .font(.footnote)
                    .foregroundStyle(p.text.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.m)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color))
                if unreachable {
                    Button(action: retry) {
                        Label("Try again", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .primary))
                    AdaptiveStack {
                        Button(action: back) {
                            Label("Hosts", systemImage: "chevron.left").frame(maxWidth: .infinity)
                        }
                        Button(action: startFresh) {
                            Label("Start fresh", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                } else {
                    AdaptiveStack {
                        Button(action: back) {
                            Label("Hosts", systemImage: "chevron.left").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary))
                        Button(action: startFresh) {
                            Label("Log in again", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KeycapButtonStyle(kind: .primary))
                    }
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

/// What the resume failure card's buttons do (the resume coordinator, in the app).
struct ResumeActions {
    var retry: @MainActor () -> Void
    var startFresh: @MainActor () -> Void
    var keepForLater: @MainActor () -> Void
}

/// The session bar's predictive-echo bolt. Each state has its own shape, not only its
/// colour: off is a struck-through bolt; armed an outline bolt; covering a filled bolt
/// on a lit cap (like a latched modifier). No animation: it changes in place, so it
/// never pulls the eye while typing.
struct PredictionGlyph: View {
    let state: PredictionIndicator.State
    @Environment(\.palette) private var p

    var body: some View {
        ZStack {
            switch state {
            case .off:
                Image(systemName: "bolt.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.textTertiary.color)
            case .armed:
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(p.stroke.color, lineWidth: 1)
                    .frame(width: 24, height: 24)
                Image(systemName: "bolt")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.textSecondary.color)
            case .covering:
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(p.accent.color)
                    .frame(width: 24, height: 24)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(p.onAccent.color)
            }
        }
        .frame(width: 24, height: 24)
        .transaction { $0.animation = nil }
        .accessibilityHidden(true)
    }
}

/// Where the hide-keyboard key lives.
/// - `.keyboardKeyInBar` (the default): in the session bar, as a show/hide keyboard
///   key. The row is 10 slots: 44 pt keys on a 440 pt phone in portrait, the same
///   pitch as the keyboard's letter keys under it, with three symbols visible.
/// - `.hideKeyInRow` (phase 1): at the right end of the row. 11 slots: 40 pt keys.
/// `-debugKeyRow classic` brings back the second for one run (comparison shots).
enum KeyRowVariant {
    case hideKeyInRow, keyboardKeyInBar

    static var current: KeyRowVariant {
        #if DEBUG
        if LaunchOptions.keyRow == "classic" { return .hideKeyInRow }
        #endif
        return .keyboardKeyInBar
    }
}
