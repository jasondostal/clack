#if DEBUG
import Foundation

/// Open sessions' launch arguments (debug builds only; see `LaunchOptions` for the rest):
///
///     -debugOpenSessions <name>,<name>,...
///                                 open these saved hosts at launch, in order (each a
///                                 session of its own; the last one on screen)
///     -debugShowSession <name>|hosts
///                                 with -debugOpenSessions: put that session on screen
///                                 instead of the last, or stay on the hosts screen
///     -debugDemoHosts YES         saved hosts connect to the demo transport (no network),
///                                 for screenshots of several sessions
///     -debugAttention <name>      with -debugDemoHosts: that host's demo asks a new host
///                                 key question first (so off screen it needs you)
///     -debugTypeSessions 'a||b'   the first session opened types "a" once running, the
///                                 second "b" ("\n" = return); instead of -debugType
///     -debugSessionMenu YES       session: open the session menu ~2.5 s in
///     -debugSessionMenuAfter <s>  how long that waits instead
///     -debugEndSession YES        with -debugSessionMenu: ask to end the session instead
///     -debugGraceExpireAfter <s>  this long after launch: as if the background grace ran
///                                 out (SSH sessions are closed, "Closed in the background")
///
/// Darwin notifications (simctl spawn <sim> notifyutil -p <name>):
///     dev.ducktyping.clack.debug.session-next      the next open session
///     dev.ducktyping.clack.debug.session-previous  the previous one
///     dev.ducktyping.clack.debug.session-leave     back to the hosts screen (keeps it)
///     dev.ducktyping.clack.debug.session-return    back to the last one on screen
///     dev.ducktyping.clack.debug.grace-expired     the background grace ran out
extension LaunchOptions {
    private static var sessionStore: UserDefaults { .standard }

    static var openSessions: [String] {
        (sessionStore.string(forKey: "debugOpenSessions") ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    static var showSession: String? { sessionStore.string(forKey: "debugShowSession") }
    static var demoHosts: Bool { sessionStore.bool(forKey: "debugDemoHosts") }
    static var attentionHost: String? { sessionStore.string(forKey: "debugAttention") }
    static var typeSessions: [Data]? {
        guard let text = sessionStore.string(forKey: "debugTypeSessions") else { return nil }
        return text.components(separatedBy: "||").map { Data($0.replacingOccurrences(of: "\\n", with: "\r").utf8) }
    }
    static var sessionMenu: Bool { sessionStore.bool(forKey: "debugSessionMenu") }
    static var sessionMenuAfter: Double? {
        let value = sessionStore.double(forKey: "debugSessionMenuAfter")
        return value > 0 ? value : nil
    }
    static var endSession: Bool { sessionStore.bool(forKey: "debugEndSession") }
    static var graceExpireAfter: Double? {
        let value = sessionStore.double(forKey: "debugGraceExpireAfter")
        return value > 0 ? value : nil
    }
}
#endif
