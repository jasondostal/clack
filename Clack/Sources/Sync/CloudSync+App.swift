import Foundation

extension CloudSync {
    /// The app's sync, started: the real iCloud store and the shared stores, plus the
    /// clean-up when another device deletes a host (its password here, its activity).
    /// Debug builds can swap in an in-memory store with `-debugSync` (screenshots).
    static func forApp(hosts: HostStore, activity: HostActivityStore, snippets: SnippetStore? = nil) -> CloudSync {
        let sync: CloudSync
        #if DEBUG
        if let state = LaunchOptions.syncState {
            sync = debug(state, hosts: hosts, snippets: snippets)
        } else {
            sync = .live(hosts: hosts, snippets: snippets)
        }
        #else
        sync = .live(hosts: hosts, snippets: snippets)
        #endif
        sync.onRemoteHostDelete = { [weak activity] id in
            activity?.forget(id)
            Task { try? await CredentialStore.shared.deletePassword(hostID: id) }
        }
        sync.start()
        return sync
    }

    #if DEBUG
    /// `-debugSync synced|unavailable|full|off`: an in-memory store in that state.
    /// "full" pads the store to Clack's budget, so the hosts can't be written.
    private static func debug(_ state: String, hosts: HostStore, snippets: SnippetStore?) -> CloudSync {
        let store = InMemoryCloudStore()
        if state == "full" {
            let pad = Data(repeating: 0x20, count: 9000)
            for index in 0..<(CloudLimits.byteBudget / 9000) { store.set(pad, forKey: "pad.\(index)") }
        }
        // Its own bookkeeping, so a debug run leaves the real sync state alone.
        let prefs = UserDefaults(suiteName: "dev.ducktyping.clack.debug-sync") ?? .standard
        prefs.removePersistentDomain(forName: "dev.ducktyping.clack.debug-sync")
        prefs.set(state != "off", forKey: CloudSync.enabledKey)
        return CloudSync(store: store, hosts: hosts, knownHosts: .shared, snippets: snippets, settings: UserDefaultsSettings(),
                         prefs: prefs, credentials: .shared, isAvailable: { state != "unavailable" })
    }
    #endif
}
