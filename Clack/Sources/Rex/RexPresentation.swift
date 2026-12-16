import ClackRex
import SwiftUI

extension RexPane {
    /// Rex's default labels are "shell" and "Shell". A named pane wins,
    /// then a window, then the session. Don't repeat defaults in the bar.
    private static func specific(_ text: String) -> Bool {
        !["", "shell", "terminal", "window"].contains(text.lowercased())
    }

    /// Rex gives a new shell a generic label. Offer a blank field on its
    /// first rename so the user can type the new name straight away.
    var nameForEditing: String { label == "shell" ? "" : label }

    var paneTitle: String {
        if Self.specific(label) { return label }
        if Self.specific(window) { return window }
        return process ?? (label.isEmpty ? "Terminal" : label)
    }

    func chipDetail(host: String) -> String? {
        [label, window, session].first {
            Self.specific($0) && $0.caseInsensitiveCompare(host) != .orderedSame
        }
    }

    func chipTitle(host: String) -> String {
        chipDetail(host: host).map { "\(host) · \($0)" } ?? host
    }

    private var components: [String] {
        var parts = [session]
        for item in [window, label] where Self.specific(item) && parts.last != item {
            parts.append(item)
        }
        return parts.filter { !$0.isEmpty }
    }

    var breadcrumb: String { components.joined(separator: " › ") }

    /// In the switcher the useful distinction is usually the work, not
    /// the tab number. Keep the local host name visible underneath it.
    var switcherTitle: String { components.last ?? paneTitle }

    func switcherContext(host: String) -> String {
        let parents = components.dropLast().filter { $0.caseInsensitiveCompare(host) != .orderedSame }
        return ([host] + parents).joined(separator: " › ")
    }

    var subtitle: String {
        var parts = [String]()
        if Self.specific(window), window != paneTitle { parts.append(window) }
        if let process, process != paneTitle, !process.isEmpty { parts.append(process) }
        if let folder, !folder.isEmpty { parts.append(folder) }
        return parts.joined(separator: " · ")
    }

    func matches(_ query: String) -> Bool {
        [session, window, label, process, folder, status?.title, status?.caption, id].compactMap { $0 }
            .contains { $0.localizedStandardContains(query) }
    }

    func takeover(confirm: @escaping () -> Void) -> ConfirmationRequest {
        ConfirmationRequest(
            title: "Take over this terminal?",
            message: "Clack will resize it for this phone. Other clients may still see and type in this pane.",
            detail: [breadcrumb], confirmTitle: "Take over", confirmSymbol: "rectangle.stack",
            destructive: true, cancelTitle: "Cancel", confirm: confirm)
    }
}

/// Rex keeps a session when its last terminal exits. Keep those names
/// searchable and available for a new window, below the usable panes.
struct RexDirectory {
    struct Group: Identifiable {
        let session: RexSession
        let panes: [RexPane]
        var id: String { session.id }
    }

    private(set) var groups = [Group]()
    private(set) var other = [RexSession]()
    private var duplicates = Set<String>()

    init(_ sessions: [RexSession], query: String, waitingOnly: Bool = false) {
        var names = Set<String>()
        for session in sessions {
            if !names.insert(session.name).inserted { duplicates.insert(session.name) }
            let match = query.isEmpty || session.name.localizedStandardContains(query)
            if session.panes.isEmpty {
                if match && !waitingOnly { other.append(session) }
            } else {
                let panes = session.panes.filter {
                    (!waitingOnly || $0.status?.state == .blocked) && (match || $0.matches(query))
                }
                if !panes.isEmpty { groups.append(Group(session: session, panes: panes)) }
            }
        }
    }

    func needsID(_ session: RexSession) -> Bool {
        session.name.isEmpty || duplicates.contains(session.name)
    }
}

extension RexProgramStatus {
    /// Keep free-form titles inside the picker. The switcher pairs the
    /// status with the local host and pane so its source is clear.
    var summary: String {
        let label: String
        switch state {
        case .blocked:
            switch kind {
            case .permission: label = "Needs approval"
            case .question: label = "Has a question"
            case .auth: label = "Needs sign-in"
            case nil: label = "Needs input"
            }
        case .working: label = "Working"
        case .error: label = "Error"
        case .done: label = "Done"
        }
        return progress.map { "\(label) · \($0)%" } ?? label
    }

    var caption: String {
        title.map { summary + " · " + $0 } ?? summary
    }

    var symbol: String {
        switch state {
        case .blocked: return "hand.raised.fill"
        case .working: return "hourglass"
        case .error: return "exclamationmark.triangle.fill"
        case .done: return "checkmark.circle.fill"
        }
    }

    func color(in p: Palette) -> Color {
        switch state {
        case .blocked: return p.stalled.color
        case .working: return p.accent.color
        case .error: return p.error.color
        case .done: return p.live.color
        }
    }
}
