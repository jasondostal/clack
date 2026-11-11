import Foundation

/// Launch arguments (`-name value`, read from the UserDefaults argument domain,
/// which is not persisted). Used for scripted runs and screenshots:
///
///     -demo YES                   open straight into the demo session
///     -open <name or hostname>    open straight into connecting to a saved host
///     -demoHostKey new|changed    demo session first asks the host key question
///                                 (sample keys, through the real trust prompt)
///
/// Debug builds only:
///
///     -debugSampleHosts YES       add example hosts if the list is empty
///     -debugSeedHost name,hostname,port,user
///                                 save a key-auth host; key text comes from the
///                                 SPLICE_DEBUG_KEY environment variable (pass it
///                                 as SIMCTL_CHILD_SPLICE_DEBUG_KEY to simctl launch),
///                                 its passphrase (if any) from SPLICE_DEBUG_KEY_PASSPHRASE
///     -debugAutoTrustNew YES      trust never-seen host keys without asking
///                                 (a CHANGED key still asks)
///     -debugType <text>           type this once the session is running ("\n" = return)
///     -debugOrientation landscape rotate the interface (simctl can't rotate)
///     -debugEditor YES            open the new-host editor
enum LaunchOptions {
    private static var defaults: UserDefaults { .standard }

    static var demo: Bool { defaults.bool(forKey: "demo") }
    static var openHost: String? { defaults.string(forKey: "open") }
    static var demoHostKey: String? { defaults.string(forKey: "demoHostKey") }

    #if DEBUG
    static var sampleHosts: Bool { defaults.bool(forKey: "debugSampleHosts") }
    static var seedHost: String? { defaults.string(forKey: "debugSeedHost") }
    static var seedKey: String? { ProcessInfo.processInfo.environment["SPLICE_DEBUG_KEY"] }
    static var seedKeyPassphrase: String? { ProcessInfo.processInfo.environment["SPLICE_DEBUG_KEY_PASSPHRASE"] }
    static var autoTrustNew: Bool { defaults.bool(forKey: "debugAutoTrustNew") }
    static var landscape: Bool { defaults.string(forKey: "debugOrientation") == "landscape" }
    static var editor: Bool { defaults.bool(forKey: "debugEditor") }
    static var typeOnStart: Data? {
        defaults.string(forKey: "debugType").map { Data($0.replacingOccurrences(of: "\\n", with: "\r").utf8) }
    }
    #else
    static var autoTrustNew: Bool { false }
    static var typeOnStart: Data? { nil }
    #endif
}
