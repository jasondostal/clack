import Foundation
import UIKit

/// iCloud sync of hosts, known hosts, settings and snippets, through iCloud key-value storage,
/// plus the "Sync keys and passwords" switch (iCloud Keychain, CredentialSync.swift).
///
/// - On by default; one master switch. Off: nothing is pushed or pulled, local data
///   stays as it is, and the stores keep their bookkeeping so turning it on again
///   merges instead of overwriting.
/// - Every merge is a full pass over the (small) store: pull what's newer, push what
///   is newer here, using the rules in SyncModel.swift. Merges run at start, when the
///   app becomes active, and whenever iCloud reports a change. A change made here is
///   pushed at once (the system batches the uploads).
/// - Joining: the first merge on a device (or after the account changes, or after
///   sync was switched off and on) puts this device's hosts that iCloud doesn't have
///   after the ones it does, instead of interleaving the two lists.
/// - Without an iCloud account (or with iCloud Drive off) the store is never touched
///   and Settings says sync is unavailable; the app works as it does without sync.
@MainActor
final class CloudSync: ObservableObject {
    enum Status: Equatable {
        /// The master switch is off.
        case off
        /// No iCloud account, or iCloud is off for apps.
        case unavailable
        /// Merged with iCloud at that time.
        case synced(Date)
        /// iCloud storage for the app is full: `count` records stay on this device only.
        case full(count: Int)
    }

    static let enabledKey = "syncEnabled"
    static let joinedKey = "syncJoined"
    static let lastSyncedKey = "syncLastSynced"
    static let settingStampsKey = "syncSettingStamps"
    static let settingSnapshotKey = "syncSettingSnapshot"

    @Published private(set) var status: Status = .off
    @Published private(set) var enabled: Bool
    @Published private(set) var keychainSynced: Bool
    @Published private(set) var keychainSwitching = false
    @Published var keychainError: String?

    /// A host was deleted on another device (clean up its password and activity here).
    var onRemoteHostDelete: ((UUID) -> Void)?

    private let store: CloudKeyValueStore
    private let hosts: HostStore
    private let knownHosts: KnownHostsStore
    private let snippets: SnippetStore?
    private let settings: SettingsBackend
    private let prefs: UserDefaults
    private let credentials: CredentialStore?
    private let isAvailable: () -> Bool
    private var unsynced = Set<String>()
    private var quotaViolated = false
    private var observers: [NSObjectProtocol] = []
    private var started = false

    init(store: CloudKeyValueStore, hosts: HostStore, knownHosts: KnownHostsStore,
         snippets: SnippetStore? = nil,
         settings: SettingsBackend, prefs: UserDefaults, credentials: CredentialStore?,
         isAvailable: @escaping () -> Bool) {
        self.store = store
        self.hosts = hosts
        self.knownHosts = knownHosts
        self.snippets = snippets
        self.settings = settings
        self.prefs = prefs
        self.credentials = credentials
        self.isAvailable = isAvailable
        enabled = prefs.object(forKey: Self.enabledKey) as? Bool ?? true
        keychainSynced = credentials?.synchronizes ?? false
    }

    /// The app's sync: the real iCloud store, the shared stores.
    static func live(hosts: HostStore, snippets: SnippetStore? = nil) -> CloudSync {
        CloudSync(store: UbiquitousCloudStore(), hosts: hosts, knownHosts: .shared, snippets: snippets,
                  settings: UserDefaultsSettings(), prefs: .standard, credentials: .shared,
                  isAvailable: { FileManager.default.ubiquityIdentityToken != nil })
    }

    /// Hooks up change tracking and merges once. Call once, at launch.
    func start(observeSystem: Bool = true) {
        guard !started else { return }
        started = true
        noteSettingChanges()
        hosts.onLocalChange = { [weak self] ids in self?.pushHosts(ids) }
        snippets?.onLocalChange = { [weak self] ids in self?.pushSnippets(ids) }
        knownHosts.onLocalChange { [weak self] name in
            // Trust happens on the transport's task; forget (Known hosts) on the main thread.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.pushPins([name]) }
            } else {
                Task { @MainActor in self?.pushPins([name]) }
            }
        }
        store.observeExternalChanges { [weak self] change in
            Task { @MainActor in self?.handle(change) }
        }
        if observeSystem {
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.settingsChangedLocally() }
            })
            observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.connect() }
            })
            observers.append(center.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil,
                                                queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.accountChanged() }
            })
        }
        if let credentials {
            Task { await credentials.finishSwitchingOn() }
        }
        connect()
    }

    private var active: Bool { enabled && isAvailable() }

    // MARK: Switches

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        prefs.set(on, forKey: Self.enabledKey)
        if on {
            // Whatever changed while off is merged, not overwritten.
            prefs.set(false, forKey: Self.joinedKey)
            connect()
        } else {
            status = .off
        }
    }

    /// The Keychain switch (see CredentialSync.swift for exactly what on and off do).
    func setKeychainSynced(_ on: Bool) async {
        guard let credentials, on != keychainSynced, !keychainSwitching else { return }
        keychainSwitching = true
        defer { keychainSwitching = false }
        do {
            try await credentials.setSynchronizes(on)
            keychainSynced = on
        } catch {
            keychainSynced = credentials.synchronizes
            keychainError = error.localizedDescription
        }
    }

    // MARK: Merging

    /// Asks the system for news and merges (start, foreground, switch on).
    func connect() {
        guard enabled else { status = .off; return }
        guard isAvailable() else { status = .unavailable; return }
        store.synchronize()
        mergeAll()
    }

    func handle(_ change: CloudChange) {
        switch change.reason {
        case .serverChange, .initialSync:
            mergeAll()
        case .quotaViolation:
            // The system stopped uploading. Make room (old deletes first) and retry.
            quotaViolated = true
            mergeAll(makeRoom: true)
        case .accountChange:
            accountChanged()
        }
    }

    /// A different iCloud account (or none): merge with its store as on first join.
    /// This device's data stays; it joins the new account's data.
    func accountChanged() {
        prefs.set(false, forKey: Self.joinedKey)
        quotaViolated = false
        unsynced = []
        connect()
    }

    /// Merges everything with the store.
    func mergeAll(makeRoom: Bool = false) {
        guard active else { status = enabled ? .unavailable : .off; return }
        let now = hosts.clock.now
        hosts.purgeTombstones(now: now)
        knownHosts.purgeForgotten(now: now)
        snippets?.purgeTombstones(now: now)
        noteSettingChanges()
        let joining = !prefs.bool(forKey: Self.joinedKey)
        var writer = Writer(store: store, makeRoom: makeRoom)
        writer.dropExpiredTombstones(now: now)
        mergeSettings(keys: SyncedSettings.all.map(\.key), joining: joining, writer: &writer)
        mergeHosts(ids: nil, joining: joining, writer: &writer)
        mergePins(names: nil, writer: &writer)
        // Last: near the limit, everything above is written before any snippet.
        if let snippets { SnippetSyncPass.merge(snippets, ids: nil, joining: joining, writer: &writer) }
        prefs.set(true, forKey: Self.joinedKey)
        finish(writer, full: true, clearsViolation: !makeRoom)
    }

    private func pushHosts(_ ids: Set<UUID>) {
        guard active else { return }
        var writer = Writer(store: store)
        mergeHosts(ids: ids, joining: false, writer: &writer)
        finish(writer, full: false)
    }

    private func pushSnippets(_ ids: Set<UUID>) {
        guard active, let snippets else { return }
        var writer = Writer(store: store)
        SnippetSyncPass.merge(snippets, ids: ids, joining: false, writer: &writer)
        finish(writer, full: false)
    }

    private func pushPins(_ names: Set<String>) {
        guard active else { return }
        var writer = Writer(store: store)
        mergePins(names: names, writer: &writer)
        finish(writer, full: false)
    }

    /// UserDefaults changed (Settings, a pinch in the terminal): push any synced setting that changed.
    func settingsChangedLocally() {
        let changed = noteSettingChanges()
        guard active, !changed.isEmpty else { return }
        var writer = Writer(store: store)
        mergeSettings(keys: changed, joining: false, writer: &writer)
        finish(writer, full: false)
    }

    private func finish(_ writer: Writer, full: Bool, clearsViolation: Bool = false) {
        if full {
            unsynced = writer.refused
        } else {
            unsynced.subtract(writer.written)
            unsynced.formUnion(writer.refused)
        }
        // After the system reported the quota full, say so until a later merge (not the
        // one answering the report) finds the store within budget.
        if clearsViolation, writer.withinBudget { quotaViolated = false }
        let date = hosts.clock.now
        prefs.set(date, forKey: Self.lastSyncedKey)
        status = unsynced.isEmpty && !quotaViolated ? .synced(date) : .full(count: max(unsynced.count, 1))
    }

    private func mergeHosts(ids: Set<UUID>?, joining: Bool, writer: inout Writer) {
        let remoteIDs = Set(writer.keys.compactMap(SyncKeys.hostID))
        let candidates = ids ?? hosts.recordIDs.union(remoteIDs)
        var toApply: [UUID: HostRecord] = [:]
        var toPush: [UUID: HostRecord] = [:]
        var remoteLive = false
        var localOnly: [UUID] = []
        for id in candidates {
            let key = SyncKeys.host(id)
            let data = writer.data(key)
            if SyncCoding.isForeign(HostRecord.self, data) { continue }
            let remote = SyncCoding.decode(HostRecord.self, from: data)
            let local = hosts.record(for: id)
            if remote?.isDeleted == false { remoteLive = true }
            if remote == nil, local?.isDeleted == false { localOnly.append(id) }
            guard let merged = HostMerge.merge(local, remote) else { continue }
            if merged != local, !(local == nil && merged.isDeleted) { toApply[id] = merged }
            // A tombstone is only written over a record; with none in the store there is
            // nothing to delete (and it may have been dropped there to make room).
            if merged != remote, !(remote == nil && merged.isDeleted) { toPush[id] = merged }
        }
        // Joining a store that already has hosts: ours that it lacks go after its own.
        if joining, remoteLive, !localOnly.isEmpty {
            let remoteMax = remoteIDs.compactMap { SyncCoding.decode(HostRecord.self, from: writer.data(SyncKeys.host($0))) }
                .filter { !$0.isDeleted }.map(\.rank).max() ?? 0
            let order = hosts.hosts.map(\.id).filter(localOnly.contains)
            let stamp = hosts.clock.tick()
            for (offset, id) in order.enumerated() {
                guard var record = toPush[id] ?? hosts.record(for: id) else { continue }
                record.rank = remoteMax + Double(offset + 1)
                record.rankModified = stamp
                toApply[id] = record
                toPush[id] = record
            }
        }
        let removed = hosts.apply(toApply)
        for id in removed { onRemoteHostDelete?(id) }
        // Hosts before deletes, so near the limit a host is written before a tombstone.
        for (id, record) in toPush.sorted(by: { !$0.value.isDeleted && $1.value.isDeleted }) {
            writer.write(SyncCoding.encode(record), forKey: SyncKeys.host(id))
        }
    }

    private func mergePins(names: Set<String>?, writer: inout Writer) {
        var candidates = names ?? knownHosts.recordNames()
        if names == nil {
            for key in writer.keys where key.hasPrefix(SyncKeys.pinPrefix) {
                if let record = SyncCoding.decode(PinRecord.self, from: writer.data(key)),
                   SyncKeys.pin(record.entry) == key {
                    candidates.insert(record.entry)
                }
            }
        }
        var toApply: [String: PinRecord?] = [:]
        for name in candidates {
            let key = SyncKeys.pin(name)
            let data = writer.data(key)
            if SyncCoding.isForeign(PinRecord.self, data) { continue }
            let remote = SyncCoding.decode(PinRecord.self, from: data).flatMap { $0.entry == name ? $0 : nil }
            let local = knownHosts.record(for: name)
            let outcome = PinMerge.resolve(local: local, remote: remote)
            if outcome.local != local { toApply[name] = outcome.local }
            if let push = outcome.push, push != remote {
                writer.write(SyncCoding.encode(push), forKey: key)
            }
        }
        knownHosts.apply(toApply)
    }

    private func mergeSettings(keys: [String], joining: Bool, writer: inout Writer) {
        var stamps = settingStamps
        var snapshot = settingSnapshot
        for key in keys {
            guard let setting = SyncedSettings.setting(key) else { continue }
            let cloudKey = SyncKeys.setting(key)
            let data = writer.data(cloudKey)
            if SyncCoding.isForeign(SettingRecord.self, data) { continue }
            let remote = SyncCoding.decode(SettingRecord.self, from: data)
                .flatMap { SyncedSettings.matches($0.value, kind: setting.kind) ? $0 : nil }
            if data != nil, remote == nil { continue }   // wrong kind: not ours to touch
            let local = SyncedSettings.value(settings.savedValue(forKey: key), kind: setting.kind).map {
                SettingRecord(value: $0, modified: stamps[key] ?? .distantPast)
            }
            // A value set before this device ever synced yields to iCloud's (joining
            // takes the user's settings); after that, the later change wins.
            let merged = local?.modified == .distantPast && remote != nil ? remote : SettingMerge.merge(local, remote)
            guard let merged else { continue }
            hosts.clock.observe(merged.modified)
            if merged.value != local?.value {
                // Recorded before the write, so the defaults notification it causes
                // isn't taken for a change made here.
                stamps[key] = merged.modified
                snapshot[key] = merged.value
                settingStamps = stamps
                settingSnapshot = snapshot
                settings.save(SyncedSettings.raw(merged.value), forKey: key)
            } else if merged.modified != local?.modified {
                stamps[key] = merged.modified
            }
            if merged != remote {
                writer.write(SyncCoding.encode(merged), forKey: cloudKey)
            }
        }
        settingStamps = stamps
        settingSnapshot = snapshot
    }

    // MARK: Settings bookkeeping

    /// Compares synced settings with the last values seen and stamps any that changed.
    /// The first time ever, values already set count as old (stamped distantPast), so
    /// a device joining takes iCloud's settings and only fills in what iCloud lacks.
    @discardableResult
    private func noteSettingChanges() -> [String] {
        var stamps = settingStamps
        var snapshot = settingSnapshot
        let first = prefs.object(forKey: Self.settingSnapshotKey) == nil
        var changed: [String] = []
        for setting in SyncedSettings.all {
            let value = SyncedSettings.value(settings.savedValue(forKey: setting.key), kind: setting.kind)
            guard value != snapshot[setting.key] else { continue }
            snapshot[setting.key] = value
            stamps[setting.key] = value == nil ? nil : (first ? .distantPast : hosts.clock.tick())
            changed.append(setting.key)
        }
        if first || !changed.isEmpty {
            settingStamps = stamps
            settingSnapshot = snapshot
        }
        return first ? [] : changed
    }

    private var settingStamps: [String: Date] {
        get {
            guard let data = prefs.data(forKey: Self.settingStampsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
        }
        set { prefs.set(SyncCoding.encode(newValue), forKey: Self.settingStampsKey) }
    }

    private var settingSnapshot: [String: SettingValue] {
        get {
            guard let data = prefs.data(forKey: Self.settingSnapshotKey) else { return [:] }
            return (try? JSONDecoder().decode([String: SettingValue].self, from: data)) ?? [:]
        }
        set { prefs.set(SyncCoding.encode(newValue), forKey: Self.settingSnapshotKey) }
    }
}

/// Writes to the store within Clack's budget (`CloudLimits`). Starts from the store's
/// current contents; a write that would go over is refused (the record stays on this
/// device and the status says so) unless room can be made by dropping deletes
/// (tombstones), oldest first. Losing a tombstone early only risks a deleted host
/// coming back from a device that was offline the whole time.
struct Writer {
    private let store: CloudKeyValueStore
    private var contents: [String: Data]
    private var bytes: Int
    private(set) var refused = Set<String>()
    private(set) var written = Set<String>()
    private(set) var madeRoom = false

    /// `makeRoom`: drop every tombstone first (the system said the quota is full).
    init(store: CloudKeyValueStore, makeRoom: Bool = false) {
        self.store = store
        contents = store.allData()
        bytes = contents.reduce(0) { $0 + CloudLimits.cost(key: $1.key, value: $1.value) }
        if makeRoom { dropTombstones(until: { _ in false }) }
    }

    var keys: [String] { Array(contents.keys) }
    func data(_ key: String) -> Data? { contents[key] }
    var usage: (keys: Int, bytes: Int) { (contents.count, bytes) }
    var withinBudget: Bool { contents.count <= CloudLimits.keyBudget && bytes <= CloudLimits.byteBudget }

    mutating func write(_ data: Data, forKey key: String) {
        guard data.count <= CloudLimits.maxRecordBytes, key.utf8.count <= CloudLimits.maxKeyBytes else {
            refused.insert(key)
            return
        }
        // Snippets live within their own share: make room among their own deletes only.
        let isSnippet = key.hasPrefix(SyncKeys.snippetPrefix)
        if isSnippet, !snippetFits(data, key) {
            dropTombstones(prefix: SyncKeys.snippetPrefix, until: { $0.snippetFits(data, key) })
        }
        if !fits(data, key) {
            dropTombstones(until: { $0.fits(data, key) })
        }
        guard fits(data, key), !isSnippet || snippetFits(data, key) else {
            refused.insert(key)
            return
        }
        bytes += CloudLimits.cost(key: key, value: data) - (contents[key].map { CloudLimits.cost(key: key, value: $0) } ?? 0)
        contents[key] = data
        store.set(data, forKey: key)
        written.insert(key)
        refused.remove(key)
    }

    private func fits(_ data: Data, _ key: String) -> Bool {
        let old = contents[key].map { CloudLimits.cost(key: key, value: $0) } ?? 0
        let newKeys = contents.count + (contents[key] == nil ? 1 : 0)
        return newKeys <= CloudLimits.keyBudget && bytes - old + CloudLimits.cost(key: key, value: data) <= CloudLimits.byteBudget
    }

    /// Whether a snippet record fits in the snippets' share of the budget.
    private func snippetFits(_ data: Data, _ key: String) -> Bool {
        var count = 0, total = 0
        for (existing, value) in contents where existing.hasPrefix(SyncKeys.snippetPrefix) && existing != key {
            count += 1
            total += CloudLimits.cost(key: existing, value: value)
        }
        return count + 1 <= CloudLimits.snippetKeyBudget
            && total + CloudLimits.cost(key: key, value: data) <= CloudLimits.snippetByteBudget
    }

    /// Removes expired tombstones from the store (any device may).
    mutating func dropExpiredTombstones(now: Date) {
        for (key, date) in tombstones() where SyncRules.isExpired(deletedAt: date, now: now) {
            remove(key)
        }
    }

    /// Drops tombstones (those under `prefix`, if given) oldest first until `done`
    /// (all of them if it never is).
    @discardableResult
    private mutating func dropTombstones(prefix: String? = nil, until done: (Writer) -> Bool) -> Int {
        var dropped = 0
        for (key, _) in tombstones().sorted(by: { $0.1 < $1.1 }) where prefix.map({ key.hasPrefix($0) }) ?? true {
            if done(self) { break }
            remove(key)
            dropped += 1
        }
        if dropped > 0 { madeRoom = true }
        return dropped
    }

    private mutating func remove(_ key: String) {
        guard let old = contents.removeValue(forKey: key) else { return }
        bytes -= CloudLimits.cost(key: key, value: old)
        store.removeObject(forKey: key)
    }

    private func tombstones() -> [(String, Date)] {
        contents.compactMap { key, data in
            if key.hasPrefix(SyncKeys.hostPrefix), let record = SyncCoding.decode(HostRecord.self, from: data),
               record.isDeleted {
                return (key, record.modified)
            }
            if key.hasPrefix(SyncKeys.pinPrefix), let record = SyncCoding.decode(PinRecord.self, from: data),
               record.isForgotten {
                return (key, record.modified)
            }
            if key.hasPrefix(SyncKeys.snippetPrefix), let record = SyncCoding.decode(SnippetRecord.self, from: data),
               record.isDeleted {
                return (key, record.modified)
            }
            return nil
        }
    }
}
