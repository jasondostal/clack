import SwiftUI

#if DEBUG
/// Find's, links' and remote copy's launch arguments (debug builds only; see
/// `LaunchOptions` for the rest):
///
///     -debugFind <text>           session: open the find bar ~2.5 s after it runs (after
///                                 -debugType's output) and search for <text>
///     -debugFindAfter <s>         how long that waits instead
///     -debugFindCase YES          with -debugFind: match case on
///     -debugFindRegex YES         with -debugFind: <text> is a regular expression
///     -debugFindStep <n>          with -debugFind: press previous (up) n times, so the
///                                 current match is back in the scrollback
///     -debugFindKeyboardDown YES  with -debugFind: put the keyboard away afterwards
///     -debugFindTiming YES        log each refresh's and search's time (NSLog)
///     -debugLinkFromProgram YES   with -debugLink: as if it were an OSC 8 link
///     -debugTapText <text>        session: ~3.5 s in, as if the last cell showing <text>
///                                 were tapped (the printed-link path, wrapped lines too)
///     -debugTapTextAfter <s>      how long that waits instead
///     -remoteCopy ask|always|never the remote copy setting, for this run only
///                                 (the argument domain wins over the saved value)
extension LaunchOptions {
    private static var findStore: UserDefaults { .standard }

    static var find: String? { findStore.string(forKey: "debugFind") }
    static var findAfter: Double {
        let value = findStore.double(forKey: "debugFindAfter")
        return value > 0 ? value : 2.5
    }
    static var findCase: Bool { findStore.bool(forKey: "debugFindCase") }
    static var findRegex: Bool { findStore.bool(forKey: "debugFindRegex") }
    static var findStep: Int { max(0, findStore.integer(forKey: "debugFindStep")) }
    static var findKeyboardDown: Bool { findStore.bool(forKey: "debugFindKeyboardDown") }
    static var linkFromProgram: Bool { findStore.bool(forKey: "debugLinkFromProgram") }
    static var tapText: String? { findStore.string(forKey: "debugTapText") }
    static var tapTextAfter: Double {
        let value = findStore.double(forKey: "debugTapTextAfter")
        return value > 0 ? value : 3.5
    }
}

/// Opens the find bar once, as -debugFind asks.
private struct FindDebugState: ViewModifier {
    let find: FindController
    @ObservedObject var session: TerminalSession
    private static var done = false

    func body(content: Content) -> some View {
        content.task {
            guard let text = LaunchOptions.find, !Self.done else { return }
            for _ in 0..<300 where session.state != .running {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? await Task.sleep(nanoseconds: UInt64(LaunchOptions.findAfter * 1_000_000_000))
            guard !Self.done else { return }
            Self.done = true
            find.open()
            find.query = FindQuery(text: text.replacingOccurrences(of: "\\n", with: "\n"),
                                   caseSensitive: LaunchOptions.findCase, regex: LaunchOptions.findRegex)
            try? await Task.sleep(nanoseconds: 700_000_000)
            for _ in 0..<LaunchOptions.findStep {
                find.previous()
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            if LaunchOptions.findKeyboardDown {
                try? await Task.sleep(nanoseconds: 300_000_000)
                find.fieldFocused = false
            }
        }
    }
}
#endif

extension View {
    /// Debug builds: -debugFind and its friends (nothing in a release build).
    func findDebugState(_ find: FindController, session: TerminalSession) -> some View {
        #if DEBUG
        return modifier(FindDebugState(find: find, session: session))
        #else
        return self
        #endif
    }
}
