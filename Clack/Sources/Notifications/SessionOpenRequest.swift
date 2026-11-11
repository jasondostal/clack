import Foundation

/// "This session wants you": the hook between a bell notification and whatever presents
/// sessions.
///
/// Tapping a bell notification opens Clack and posts `SessionOpenRequest.openRequested`
/// (on `NotificationCenter.default`) with the session's id under `sessionIDKey` in
/// `userInfo`. Nothing observes it yet: today there is one session at a time, on screen
/// as a full-screen cover, so opening the app already shows it. The multi-session
/// presentation should observe it and bring the session whose
/// `SessionOpenRequest.id(for:)` matches to the front, and set `frontSessionID` to the
/// session it shows (so a bell from a session behind it notifies).
///
/// Session ids live only as long as the process: a notification tapped after iOS ended
/// the app finds no session with its id, and the app simply opens.
enum SessionOpenRequest {
    static let openRequested = Notification.Name("dev.ducktyping.clack.sessionAttention.open")
    /// `userInfo` key: the session's id, as a `UUID` in the posted notification and as
    /// its string in a bell notification's payload.
    static let sessionIDKey = "sessionID"

    /// The session in front, for presentations that keep several terminals alive. nil:
    /// a session counts as on screen while its terminal view is in a window.
    @MainActor static var frontSessionID: UUID?

    /// The last session a notification tap asked for (for a presenter that starts
    /// observing after the tap).
    @MainActor private(set) static var lastRequest: UUID?

    @MainActor private static let ids = NSMapTable<TerminalSession, NSUUID>.weakToStrongObjects()

    /// A stable id for `session`, for as long as it exists.
    @MainActor
    static func id(for session: TerminalSession) -> UUID {
        if let id = ids.object(forKey: session) { return id as UUID }
        let id = UUID()
        ids.setObject(id as NSUUID, forKey: session)
        return id
    }

    /// What a bell notification carries, to find its session again.
    static func payload(sessionID: UUID) -> [String: String] {
        [sessionIDKey: sessionID.uuidString]
    }

    static func sessionID(in userInfo: [AnyHashable: Any]) -> UUID? {
        (userInfo[sessionIDKey] as? String).flatMap(UUID.init(uuidString:))
    }

    /// A bell notification for `sessionID` was tapped.
    @MainActor
    static func requestOpen(sessionID: UUID, center: NotificationCenter = .default) {
        lastRequest = sessionID
        center.post(name: openRequested, object: nil, userInfo: [sessionIDKey: sessionID])
    }
}
