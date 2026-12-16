import Foundation

/// Launch arguments (`-name value`, read from the UserDefaults argument domain,
/// which is not persisted). Used for scripted runs and screenshots:
///
///     -demo YES                   open straight into the demo session
///     -open <name or hostname>    open straight into connecting to a saved host
///     -demoHostKey new|changed    demo session first asks the host key question
///                                 (sample keys, through the real trust prompt)
///     -demoAuth password|rejected demo session first asks for a password (it
///                                 accepts "demo"); "rejected" submits a wrong one
///                                 for you so the retry prompt shows
///     -demoAuth questions|questions-rejected
///                                 demo session's "server" asks its own questions
///                                 (keyboard-interactive: password and a code, with
///                                 an instruction) in the prompt card; "rejected"
///                                 shows it as after a turned-down try
///     -demoStall YES              demo link reports "stalled" about 1 s in and
///                                 "live" again at 25 s (the link-health banner)
///     -demoEchoDelay <seconds>    demo echoes typing this late and predicts it
///                                 meanwhile (predicted local echo, as over a slow
///                                 link); its history then shows the screenshot line
///     -demoPredictFlagged YES     with -demoEchoDelay: predictions are underlined
///     -demoFiles YES              the file browser shows the in-memory demo tree
///                                 for every host (no server)
///     -palette a|b                colour palette candidate (default a)
///     -predictionMode adaptive|always|never
///                                 the prediction setting, for this run only
///
/// Debug builds only:
///
///     -debugSampleHosts YES       add example hosts (and example trusted host keys)
///                                 if the lists are empty
///     -debugSeedHost name,hostname,port,user[,ssh|mosh|rex][;name,...]
///                                 save a key-auth host (several: ";" between them,
///                                 all with the same key); key text comes from the
///                                 CLACK_DEBUG_KEY environment variable (pass it
///                                 as SIMCTL_CHILD_CLACK_DEBUG_KEY to simctl launch),
///                                 its passphrase (if any) from CLACK_DEBUG_KEY_PASSPHRASE
///     -debugAutoTrustNew YES      trust never-seen host keys without asking
///                                 (a CHANGED key still asks)
///     -debugType <text>           type this once the session is running ("\n" = return)
///     -debugTypeInterval <ms>     type it one key at a time, this far apart
///     -debugOrientation landscape rotate the interface (simctl can't rotate)
///     -debugEditor YES|<name>     open the host editor: new host, or the saved host
///                                 with that name
///     -debugQuickConnect YES|<text>
///                                 open quick connect (prefilled with <text>)
///     -debugKnownHosts YES        open the known hosts screen
///     -debugKeys YES              open the keys screen
///     -debugSaveOffer user@host[:port]
///                                 show the "save this host?" offer on the hosts list
///     -debugFontSize <points>     terminal font size for this run (not saved)
///     -debugKeyPress <legend>     hold that accessory key down (esc, ctrl, |, left …)
///     -debugCtrl oneShot|locked   start with sticky ctrl latched
///     -debugStripOffset <keys>    scroll the symbol strip this many keys in
///     -debugFreshHosts YES        start with no saved hosts (deletes them)
///     -debugEditorFill <text>     type/paste this into the editor's hostname field
///     -debugEditorFocus <field>   focus an editor field (name, hostname, port,
///                                 username, password, command) with the keyboard up
///     -debugEditorSave YES        press Save in the editor (shows its problems)
///     -debugConnectHold <step>    demo connect stops at a step (connecting,
///                                 hostKey, authenticating) to show the progress card;
///                                 "fail" fails at sign-in (the failed card)
///     -debugSettings YES          open the settings screen
///     -debugAcknowledgements YES  with -debugSettings: open its acknowledgements
///     -debugMoshDelay <ms>        mosh sessions add this one-way delay in each
///                                 direction on our side (a slow link to a near server)
///     -debugSelectTheme a|b       with -debugSettings: pick that theme ~1 s after
///                                 opening (the theme changes in place)
///     -debugReorder YES           hosts list in reorder mode (drag handles)
///     -debugSampleKeys YES        add example keys (placeholder text, not real keys)
///                                 unless they're there; build box and pi use one
///     -debugKeyImport YES|bad|filled|rsa
///                                 open the key import panel (from Keys): empty,
///                                 with text that isn't a key, with a sample key,
///                                 or with a sample PEM (RSA) key
///     -debugKeyDelete <name>      Keys: ask to delete that key (the warning)
///     -debugKeyGenerate ed25519|enclave|enclave-form|form
///                                 open the new key panel (from Keys); ed25519 and
///                                 enclave generate that kind at once (shows its
///                                 public key), enclave-form starts on the enclave
///     -debugKeyDetail <name>      Keys: open that key's panel (public key, delete)
///     -debugForgetHost <hostname> Known hosts: ask to forget that host's key
///     -debugPaste <text>          session: paste this as if from the clipboard
///                                 ("\n" = newline; several lines ask first)
///     -debugLink <url>            session: as if that link were tapped
///     -debugPinchReadout YES      session: show the text size readout as if pinching
///     -debugPinchTo <points>      session: change the text size ~1 s in, the way a
///                                 pinch does (saved, resize sent to the transport)
///     -debugKeyRow classic        the phase-1 key row (hide key in the row, 40 pt keys)
///     -debugHostKeyConfirm YES    changed host key card: already at the second step
///     -debugHideKeyboard YES      session: hide the keyboard ~2.5 s in
///     -debugSelectAll YES         session: select all ~2.5 s in (selection colours)
///     -debugDeleteHost <name>     hosts list: ask to delete that host
///     -debugSync synced|unavailable|full|off
///                                 iCloud sync against an in-memory store (never the
///                                 real one) in that state: "full" pads it to the
///                                 budget so hosts can't be written; with -debugSettings
///                                 Settings opens at its iCloud section
///     -debugSyncAsk on|off        with -debugSettings: the "Sync keys and passwords"
///                                 confirmation for turning it on (or off)
///     -debugNoAutoResume YES      at launch, list stored mosh sessions on the hosts
///                                 screen instead of reopening the newest
///     -debugResumeTimeout <s>     how long a resume waits for the server (default 15)
///     -debugFiles YES|<name>      open the file browser: the demo tree, or the saved
///                                 host with that name (add -demoFiles YES for the
///                                 demo tree under that host's name)
///     -debugFilesPath <path>      file browser: go to this folder once connected
///     -debugFilesHidden YES       file browser: show hidden files
///     -debugFilesTransfer YES     file browser (demo tree): start downloads, so the
///                                 transfer tray shows running and finished ones
///     -debugFilesNewFolder YES    file browser: the new folder card
///     -debugFilesDelete <name>    file browser: ask to delete that entry
///     -debugFilesNotice YES       file browser (demo tree): try a folder without
///                                 permission, so the problem notice shows
///     -debugSessionFiles YES|<url> session: press the session bar's Files key ~3 s
///                                 after it shows; a file:// URL stands in for the
///                                 terminal's OSC 7 working directory (the demo
///                                 session opens the demo tree)
///     -debugSessionFilesClose <s> with -debugSessionFiles: close Files this long after
///                                 opening it (back to the terminal: keyboard, focus)
///     -debugSuspendExitAfter <s>  this long after launch: suspend every mosh session
///                                 as on going to the background, then exit(0), as if
///                                 iOS had ended the app there
///
/// Snippets' own debug arguments are in SnippetLaunchOptions.swift; open sessions'
/// (several at once, switching, the background grace) in SessionLaunchOptions.swift.
///
/// Debug builds also take Darwin notifications (simctl spawn <sim> notifyutil -p <name>):
///     dev.ducktyping.clack.debug.suspend       suspend every mosh session (stays open)
///     dev.ducktyping.clack.debug.resume        resume them, as on returning to the foreground
///     dev.ducktyping.clack.debug.suspend-exit  suspend every mosh session, then exit(0)
enum LaunchOptions {
    private static var defaults: UserDefaults { .standard }

    static var demo: Bool { defaults.bool(forKey: "demo") }
    static var openHost: String? { defaults.string(forKey: "open") }
    static var demoHostKey: String? { defaults.string(forKey: "demoHostKey") }
    static var demoAuth: String? { defaults.string(forKey: "demoAuth") }
    static var demoStall: Bool { defaults.bool(forKey: "demoStall") }
    static var demoEchoDelay: Double? {
        let value = defaults.double(forKey: "demoEchoDelay")
        return value > 0 ? value : nil
    }
    static var demoPredictFlagged: Bool { defaults.bool(forKey: "demoPredictFlagged") }
    static var demoFiles: Bool { defaults.bool(forKey: "demoFiles") }

    #if DEBUG
    static var sampleHosts: Bool { defaults.bool(forKey: "debugSampleHosts") }
    static var seedHost: String? { defaults.string(forKey: "debugSeedHost") }
    static var seedKey: String? { ProcessInfo.processInfo.environment["CLACK_DEBUG_KEY"] }
    static var seedKeyPassphrase: String? { ProcessInfo.processInfo.environment["CLACK_DEBUG_KEY_PASSPHRASE"] }
    static var autoTrustNew: Bool { defaults.bool(forKey: "debugAutoTrustNew") }
    static var landscape: Bool { defaults.string(forKey: "debugOrientation") == "landscape" }
    static var editor: String? { defaults.string(forKey: "debugEditor") }
    static var quickConnect: String? { defaults.string(forKey: "debugQuickConnect") }
    static var knownHosts: Bool { defaults.bool(forKey: "debugKnownHosts") }
    static var keys: Bool { defaults.bool(forKey: "debugKeys") }
    static var saveOffer: String? { defaults.string(forKey: "debugSaveOffer") }
    static var debugFontSize: CGFloat? {
        let value = defaults.double(forKey: "debugFontSize")
        return value > 0 ? CGFloat(value) : nil
    }
    static var moshDelay: Int { max(0, defaults.integer(forKey: "debugMoshDelay")) }
    static var debugKeyPress: String? { defaults.string(forKey: "debugKeyPress") }
    static var debugCtrl: String? { defaults.string(forKey: "debugCtrl") }
    static var debugStripOffset: Int? { defaults.object(forKey: "debugStripOffset") == nil ? nil : defaults.integer(forKey: "debugStripOffset") }
    static var freshHosts: Bool { defaults.bool(forKey: "debugFreshHosts") }
    static var editorFill: String? { defaults.string(forKey: "debugEditorFill") }
    static var editorFocus: String? { defaults.string(forKey: "debugEditorFocus") }
    static var editorSave: Bool { defaults.bool(forKey: "debugEditorSave") }
    static var connectHold: String? { defaults.string(forKey: "debugConnectHold") }
    static var settings: Bool { defaults.bool(forKey: "debugSettings") }
    static var acknowledgements: Bool { defaults.bool(forKey: "debugAcknowledgements") }
    static var selectTheme: String? { defaults.string(forKey: "debugSelectTheme") }
    static var reorder: Bool { defaults.bool(forKey: "debugReorder") }
    static var sampleKeys: Bool { defaults.bool(forKey: "debugSampleKeys") }
    static var keyImport: String? { defaults.string(forKey: "debugKeyImport") }
    static var keyDelete: String? { defaults.string(forKey: "debugKeyDelete") }
    static var keyGenerate: String? { defaults.string(forKey: "debugKeyGenerate") }
    static var keyDetail: String? { defaults.string(forKey: "debugKeyDetail") }
    static var forgetHost: String? { defaults.string(forKey: "debugForgetHost") }
    static var paste: String? {
        defaults.string(forKey: "debugPaste").map { $0.replacingOccurrences(of: "\\n", with: "\n") }
    }
    static var link: String? { defaults.string(forKey: "debugLink") }
    static var pinchReadout: Bool { defaults.bool(forKey: "debugPinchReadout") }
    static var pinchTo: CGFloat? {
        let value = defaults.double(forKey: "debugPinchTo")
        return value > 0 ? CGFloat(value) : nil
    }
    static var keyRow: String? { defaults.string(forKey: "debugKeyRow") }
    static var hostKeyConfirm: Bool { defaults.bool(forKey: "debugHostKeyConfirm") }
    static var hideKeyboard: Bool { defaults.bool(forKey: "debugHideKeyboard") }
    static var selectAll: Bool { defaults.bool(forKey: "debugSelectAll") }
    static var deleteHost: String? { defaults.string(forKey: "debugDeleteHost") }
    static var syncState: String? { defaults.string(forKey: "debugSync") }
    static var syncAsk: String? { defaults.string(forKey: "debugSyncAsk") }
    static var typeInterval: Double? {
        let ms = defaults.double(forKey: "debugTypeInterval")
        return ms > 0 ? ms / 1000 : nil
    }
    static var typeOnStart: Data? {
        defaults.string(forKey: "debugType").map { Data($0.replacingOccurrences(of: "\\n", with: "\r").utf8) }
    }
    static var noAutoResume: Bool { defaults.bool(forKey: "debugNoAutoResume") }
    static var files: String? { defaults.string(forKey: "debugFiles") }
    static var filesPath: String? { defaults.string(forKey: "debugFilesPath") }
    static var filesHidden: Bool { defaults.bool(forKey: "debugFilesHidden") }
    static var filesTransfer: Bool { defaults.bool(forKey: "debugFilesTransfer") }
    static var filesNewFolder: Bool { defaults.bool(forKey: "debugFilesNewFolder") }
    static var filesDelete: String? { defaults.string(forKey: "debugFilesDelete") }
    static var filesNotice: Bool { defaults.bool(forKey: "debugFilesNotice") }
    static var sessionFiles: String? { defaults.string(forKey: "debugSessionFiles") }
    static var sessionFilesCloseAfter: Double? {
        let value = defaults.double(forKey: "debugSessionFilesClose")
        return value > 0 ? value : nil
    }
    static var resumeTimeout: Double? {
        let value = defaults.double(forKey: "debugResumeTimeout")
        return value > 0 ? value : nil
    }
    static var suspendExitAfter: Double? {
        let value = defaults.double(forKey: "debugSuspendExitAfter")
        return value > 0 ? value : nil
    }

    /// "YES"-style values mean "on, no argument".
    static func isFlag(_ value: String) -> Bool {
        ["yes", "true", "1"].contains(value.lowercased())
    }
    #else
    static var autoTrustNew: Bool { false }
    static var typeOnStart: Data? { nil }
    static var typeInterval: Double? { nil }
    static var moshDelay: Int { 0 }
    static var connectHold: String? { nil }
    static var noAutoResume: Bool { false }
    static var resumeTimeout: Double? { nil }
    #endif
}
