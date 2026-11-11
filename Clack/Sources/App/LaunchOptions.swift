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
///     -demoStall YES              demo link reports "stalled" about 1 s in and
///                                 "live" again at 25 s (the link-health banner)
///     -demoEchoDelay <seconds>    demo echoes typing this late and predicts it
///                                 meanwhile (predicted local echo, as over a slow
///                                 link); its history then shows the screenshot line
///     -demoPredictFlagged YES     with -demoEchoDelay: predictions are underlined
///     -palette a|b                colour palette candidate (default a)
///     -predictionMode adaptive|always|never
///                                 the prediction setting, for this run only
///
/// Debug builds only:
///
///     -debugSampleHosts YES       add example hosts (and example trusted host keys)
///                                 if the lists are empty
///     -debugSeedHost name,hostname,port,user[,ssh|mosh]
///                                 save a key-auth host; key text comes from the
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
///     -debugFontSize <points>     terminal font size (default 13)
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
///     -debugMoshDelay <ms>        mosh sessions add this one-way delay in each
///                                 direction on our side (a slow link to a near server)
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
    static var fontSize: CGFloat {
        let value = defaults.double(forKey: "debugFontSize")
        return value > 0 ? CGFloat(value) : 13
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
    static var typeInterval: Double? {
        let ms = defaults.double(forKey: "debugTypeInterval")
        return ms > 0 ? ms / 1000 : nil
    }
    static var typeOnStart: Data? {
        defaults.string(forKey: "debugType").map { Data($0.replacingOccurrences(of: "\\n", with: "\r").utf8) }
    }

    /// "YES"-style values mean "on, no argument".
    static func isFlag(_ value: String) -> Bool {
        ["yes", "true", "1"].contains(value.lowercased())
    }
    #else
    static var autoTrustNew: Bool { false }
    static var typeOnStart: Data? { nil }
    static var typeInterval: Double? { nil }
    static var fontSize: CGFloat { 13 }
    static var moshDelay: Int { 0 }
    static var connectHold: String? { nil }
    #endif
}
