import ClackTransport
import SwiftUI

/// What a file browser opened from a live session brings with it, so it doesn't ask
/// again for what the session already settled. Memory only: nothing here is saved.
struct FilesHandoff: Equatable {
    /// False for a quick-connect (unsaved) host: there is no saved host to keep a
    /// secret for, so the Files prompt doesn't offer to save one either.
    var canSaveSecrets: Bool
    /// The password or passphrase the user typed for this session (not one from the
    /// Keychain, which Files finds itself). Tried first; a rejection asks as usual.
    var typedSecret: String?
    /// Where to start: the terminal's working directory, if it reported one.
    var startPath: String?
}

/// Files opened from the session screen: the panel to show (sheet item).
struct SessionFilesPanel: Identifiable {
    let id = UUID()
    let target: FilesTarget
    let handoff: FilesHandoff
}

/// The session screen's Files entry point, as plain decisions so they can be tested.
enum SessionFiles {
    /// What Files connects to for a session: the session's host over SSH (a mosh
    /// host's SSH settings, as from the host card), saved or not; the demo tree for
    /// the demo session.
    static func target(for session: SessionTarget) -> FilesTarget {
        switch session {
        case .host(let host), .quick(let host): return .host(host)
        case .resumed(let record): return .host(record.host)
        case .demo: return .demo
        }
    }

    /// The Files key shows while the session is running: not while connecting (the
    /// host key and credential aren't settled), suspended or resuming (the network
    /// may be gone), or ended (its card is up).
    static func isOffered(state: TerminalSession.State) -> Bool {
        state == .running
    }

    /// The handoff for a session's Files panel. `typedSecret` is the session
    /// connector's in-memory secret (nil when none was typed: saved in the Keychain,
    /// an unencrypted or Secure Enclave key, or a resumed session that never signed in).
    static func handoff(for session: SessionTarget, typedSecret: String?, workingDirectory: String?) -> FilesHandoff {
        let isSaved = session.login?.isSaved ?? false
        let secret: String?
        switch session {
        case .demo: secret = nil
        default: secret = typedSecret
        }
        return FilesHandoff(canSaveSecrets: isSaved, typedSecret: secret,
                            startPath: startPath(fromReportedDirectory: workingDirectory))
    }

    /// The folder in an OSC 7 report ("file://host/path", percent-encoded), or nil to
    /// start at the remote home. The host part is not compared with the address we
    /// connected to (a server rarely knows itself by that name); a folder that doesn't
    /// exist over SFTP falls back to home in the browser.
    static func startPath(fromReportedDirectory reported: String?) -> String? {
        guard let reported = reported?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty else {
            return nil
        }
        let path: String
        if reported.hasPrefix("/") {
            path = reported.removingPercentEncoding ?? reported
        } else {
            guard let url = URL(string: reported), let scheme = url.scheme?.lowercased(),
                  scheme == "file" || scheme == "kitty-shell-cwd" else { return nil }
            // URL.path decodes and drops a trailing slash.
            path = url.path
        }
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }
}

/// The session bar's Files key: opens the host's files in a panel over the terminal,
/// over a connection of its own (the terminal is not touched).
struct FilesKey: View {
    /// The session's name, for VoiceOver (the bar may not show it in portrait).
    let title: String
    let action: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        Button(action: action) {
            Image(systemName: "folder")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.textSecondary.color)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Files")
        .accessibilityHint("Browses the files on \(title)")
        #if DEBUG
        .task {
            // -debugSessionFiles: press this key once, a moment after it appears (time
            // for a working directory typed with -debugType to be reported).
            guard LaunchOptions.sessionFiles != nil, !Self.debugPressed else { return }
            Self.debugPressed = true
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            action()
        }
        #endif
    }

    #if DEBUG
    private static var debugPressed = false
    #endif
}
