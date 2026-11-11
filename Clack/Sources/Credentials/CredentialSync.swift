import Foundation
import Security

/// Which Keychain items `CredentialStore` reads and writes.
enum KeychainScope: Equatable {
    /// This device only (`kSecAttrSynchronizable` false), `WhenUnlockedThisDeviceOnly`.
    case local
    /// iCloud Keychain (`kSecAttrSynchronizable` true), `WhenUnlocked`: a synchronizable
    /// item can't be ThisDeviceOnly. Reads also find a this-device copy (`Any`), so
    /// nothing goes missing halfway through switching over.
    case synced

    var writesSynchronizable: CFBoolean { self == .synced ? kCFBooleanTrue : kCFBooleanFalse }

    /// For queries that should see every copy in this scope (list, delete).
    var queryValue: Any { self == .synced ? kSecAttrSynchronizableAny : kCFBooleanFalse as Any }

    /// Single-item reads: the synced copy first, then a leftover local one.
    var readOrder: [Any] { self == .synced ? [kCFBooleanTrue as Any, kCFBooleanFalse as Any] : [kCFBooleanFalse as Any] }

    var accessibility: CFString {
        self == .synced ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }
}

/// Turning "Sync keys and passwords" on and off. Only this store's two services
/// (`<prefix>.password`, `<prefix>.privatekey`) are touched, named one by one; other
/// Keychain items of the app (mosh session secrets, say) never sync.
///
/// On: every this-device item gets a synchronizable copy (if iCloud Keychain already
///     has one for the same account, the newer of the two by modification date is
///     kept), then the this-device copy is deleted. The choice is saved first, so a
///     switch cut short (app killed) still reads every item, and is finished at the
///     next launch by `finishSwitchingOn`.
/// Off: every synchronizable item gets a this-device copy (newer wins as above); the
///     synchronizable copies are left alone. Deleting them would delete them on every
///     device (that is what deleting a synchronizable item does), so turning sync off
///     here never takes a key away from another device. From then on this device reads
///     and writes its own copies only; the copies in iCloud Keychain stay on the user's
///     other devices until deleted there (or here, with sync on).
extension CredentialStore {
    struct SwitchResult: Equatable {
        /// Items copied into the new form.
        var copied: Int
    }

    /// Switches on or off as described above. Throws (and stays in the old mode for
    /// "off") if an item can't be copied.
    @discardableResult
    func setSynchronizes(_ on: Bool) async throws -> SwitchResult {
        if on {
            synchronizes = true
            return try await run { try self.copyAll(fromSynchronizable: false) }
        }
        let result = try await run { try self.copyAll(fromSynchronizable: true) }
        synchronizes = false
        return result
    }

    /// Finishes a switch to "on" that was interrupted, and moves any this-device item
    /// written while it was off (cheap when there is nothing to do). Call at launch.
    func finishSwitchingOn() async {
        guard synchronizes else { return }
        do { try await run { _ = try self.copyAll(fromSynchronizable: false) } } catch {
            NSLog("Clack: Keychain sync switch-over: %@", "\(error)")
        }
    }

    private func copyAll(fromSynchronizable source: Bool) throws -> SwitchResult {
        var copied = 0
        for service in [passwordService, keyService] {
            for item in try Self.items(service: service, synchronizable: source) {
                let other = try Self.items(service: service, synchronizable: !source, account: item.account).first
                if other == nil || (item.modified ?? .distantPast) > (other?.modified ?? .distantPast) {
                    try Self.upsert(service: service, account: item.account, label: item.label, data: item.data,
                                    scope: source ? .local : .synced)
                    copied += 1
                }
                // To synced: the local copy goes (upsert already removed it if it wrote;
                // this covers "iCloud's copy was newer"). To local: iCloud's copy stays.
                if !source {
                    try Self.delete(service: service, account: item.account, synchronizable: kCFBooleanFalse as Any)
                }
            }
        }
        return SwitchResult(copied: copied)
    }

    struct KeychainItem {
        var account: String
        var label: String?
        var data: Data
        var modified: Date?
    }

    static func items(service: String, synchronizable: Bool, account: String? = nil) throws -> [KeychainItem] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue as Any : kCFBooleanFalse as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        let rows = (result as? [[String: Any]]) ?? (result as? [String: Any]).map { [$0] } ?? []
        return rows.compactMap { attrs in
            guard let account = attrs[kSecAttrAccount as String] as? String,
                  let data = attrs[kSecValueData as String] as? Data else { return nil }
            return KeychainItem(account: account, label: attrs[kSecAttrLabel as String] as? String, data: data,
                                modified: attrs[kSecAttrModificationDate as String] as? Date)
        }
    }

    /// How many items this store holds in each form (for tests and the debug log).
    func counts() async throws -> (local: Int, synchronizable: Int) {
        try await run {
            var local = 0, synced = 0
            for service in [self.passwordService, self.keyService] {
                local += try Self.items(service: service, synchronizable: false).count
                synced += try Self.items(service: service, synchronizable: true).count
            }
            return (local, synced)
        }
    }
}
