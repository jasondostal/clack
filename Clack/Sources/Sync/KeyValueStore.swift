import Foundation

/// Why the cloud store changed under us (`NSUbiquitousKeyValueStoreChangeReasonKey`).
enum CloudChangeReason: Equatable, Sendable {
    /// Another device wrote; `keys` changed.
    case serverChange
    /// The first download for this account arrived (the store was empty until now).
    case initialSync
    /// The app's share of iCloud key-value storage is full; writes no longer upload.
    case quotaViolation
    /// The device's iCloud account changed; the store now holds the new account's data.
    case accountChange
}

struct CloudChange: Equatable, Sendable {
    var reason: CloudChangeReason
    var keys: [String]
}

/// The few calls Clack makes on `NSUbiquitousKeyValueStore`, behind a protocol so the
/// merge rules can be tested with an in-memory store (and two simulated devices).
/// Every value Clack writes is `Data` (a small JSON document).
protocol CloudKeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func removeObject(forKey key: String)
    /// Every key and value in the store (as this device currently sees it).
    func allData() -> [String: Data]
    /// Asks the system to exchange changes with iCloud soon. Cheap; not a network round trip.
    @discardableResult func synchronize() -> Bool
    /// Starts delivering `didChangeExternally` notifications to `handler` (on any thread).
    func observeExternalChanges(_ handler: @escaping @Sendable (CloudChange) -> Void)
}

/// iCloud key-value storage limits, and the share Clack lets itself use. The real
/// limits are 1 MB and 1024 keys per app, 64-byte keys; Clack stops adding records a
/// little before either so a burst of edits never hits the hard wall.
enum CloudLimits {
    static let maxKeys = 1024
    static let maxBytes = 1_000_000
    static let maxKeyBytes = 64
    /// Clack's own ceilings.
    static let keyBudget = 1000
    static let byteBudget = 900_000
    /// One record bigger than this is not synced (a host with a pasted essay in its
    /// startup command, say); it stays on this device.
    static let maxRecordBytes = 16 * 1024

    /// What a key and its value count against the quota (both count).
    static func cost(key: String, value: Data) -> Int { key.utf8.count + value.count }
}

/// The real store.
final class UbiquitousCloudStore: CloudKeyValueStore, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore
    private var observer: NSObjectProtocol?

    init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func data(forKey key: String) -> Data? { store.data(forKey: key) }
    func set(_ data: Data, forKey key: String) { store.set(data, forKey: key) }
    func removeObject(forKey key: String) { store.removeObject(forKey: key) }

    func allData() -> [String: Data] {
        store.dictionaryRepresentation.compactMapValues { $0 as? Data }
    }

    @discardableResult func synchronize() -> Bool { store.synchronize() }

    func observeExternalChanges(_ handler: @escaping @Sendable (CloudChange) -> Void) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: nil
        ) { note in
            let info = note.userInfo ?? [:]
            let raw = info[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            let keys = info[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            handler(CloudChange(reason: Self.reason(raw), keys: keys))
        }
    }

    static func reason(_ raw: Int?) -> CloudChangeReason {
        switch raw {
        case NSUbiquitousKeyValueStoreInitialSyncChange: return .initialSync
        case NSUbiquitousKeyValueStoreQuotaViolationChange: return .quotaViolation
        case NSUbiquitousKeyValueStoreAccountChange: return .accountChange
        default: return .serverChange
        }
    }
}

/// A store in memory: one device, no cloud. Debug screenshots use it (so a debug run
/// never writes to the real iCloud store); tests build two-device setups on top.
final class InMemoryCloudStore: CloudKeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var handler: (@Sendable (CloudChange) -> Void)?
    private(set) var synchronizeCount = 0

    init(_ values: [String: Data] = [:]) { self.values = values }

    func data(forKey key: String) -> Data? { lock.withLock { values[key] } }
    func set(_ data: Data, forKey key: String) { lock.withLock { values[key] = data } }
    func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
    func allData() -> [String: Data] { lock.withLock { values } }
    @discardableResult func synchronize() -> Bool { lock.withLock { synchronizeCount += 1 }; return true }
    func observeExternalChanges(_ handler: @escaping @Sendable (CloudChange) -> Void) {
        lock.withLock { self.handler = handler }
    }

    /// Delivers a change notification as the system would.
    func post(_ change: CloudChange) {
        let handler = lock.withLock { self.handler }
        handler?(change)
    }
}
