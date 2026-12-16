import Foundation

/// The picker borrows the control socket while it is on screen. Reading the
/// directory or a preview never claims a terminal, types or resizes a PTY.
public struct RexBrowser: Sendable {
    public let sessions: [RexSession]
    public let reload: @Sendable () async throws -> [RexSession]
    public let preview: @Sendable (RexPane) async throws -> String

    /// While this picker is open, Rex can update a program's status on a row.
    /// The newest full snapshot is sufficient even if the UI is busy.
    public internal(set) var updates: AsyncStream<[RexSession]>? = nil

    public var panes: [RexPane] { sessions.flatMap(\.panes) }
}

public struct RexSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public internal(set) var panes: [RexPane]
}

public struct RexPane: Identifiable, Equatable, Sendable {
    public let sessionID: String
    public let session: String
    public let window: String
    public let id: String
    public internal(set) var label: String
    public internal(set) var owner: String?
    public internal(set) var process: String?
    public internal(set) var folder: String?
    public internal(set) var status: RexProgramStatus?

    var target: [String: String] { ["session_id": sessionID, "block_id": id] }
}

public struct RexProgramStatus: Equatable, Sendable {
    public enum State: String, Sendable, CaseIterable {
        // Highest priority first. Unknown states and idle reports are quiet.
        case blocked, error, working, done
    }
    public enum Kind: String, Sendable {
        case permission, question, auth
    }
    public let state: State
    public let title: String?
    public let progress: Int?
    public internal(set) var kind: Kind? = nil
}

public enum RexSelection: Sendable {
    case attach(RexPane)
    case create(String)
    case newWindow(sessionID: String, name: String)
}

public typealias RexSelector = @MainActor @Sendable (RexBrowser) async throws -> RexSelection

/// Server-supplied labels appear in trusted controls beside local host names.
/// Keep them single-line and strip directional overrides and control bytes.
extension String {
    var rexLabel: String {
        let clean = unicodeScalars.lazy.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
                !$0.properties.isBidiControl
        }.prefix(160)
        return String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
