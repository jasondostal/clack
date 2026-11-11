import ClackTransport
import CryptoKit
import XCTest
@testable import Clack

/// Keys made on the device: Ed25519 stored like imports, device-bound P-256 keys (the
/// debug stand-in here: the Simulator has no reliable Secure Enclave), the sync rule
/// that keeps device-bound keys out of iCloud Keychain, and the connector handing
/// them to the carriers as `Credential.signingKey`.
final class KeyGenerationTests: XCTestCase {
    private var store: CredentialStore!
    private var prefix: String!

    override func setUp() {
        prefix = "dev.ducktyping.clack.keygentest." + UUID().uuidString.prefix(8)
        store = CredentialStore(servicePrefix: prefix, preferences: nil)
    }

    override func tearDown() {
        for service in [store.passwordService, store.keyService, store.deviceKeyService] {
            for synchronizable in [true, false] {
                for item in (try? CredentialStore.items(service: service, synchronizable: synchronizable)) ?? [] {
                    try? CredentialStore.delete(service: service, account: item.account,
                                                synchronizable: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any)
                }
            }
        }
    }

    private func deviceItems(synchronizable: Bool) throws -> Int {
        try CredentialStore.items(service: store.deviceKeyService, synchronizable: synchronizable).count
    }

    /// The SSH wire fields of a public key line's base64 blob.
    private func wireFields(_ line: String) throws -> [Data] {
        let parts = line.split(separator: " ")
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        var bytes = [UInt8](try XCTUnwrap(Data(base64Encoded: String(parts[1]))))
        var fields: [Data] = []
        while bytes.count >= 4 {
            let length = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
            XCTAssertLessThanOrEqual(4 + length, bytes.count)
            fields.append(Data(bytes[4..<4 + length]))
            bytes.removeFirst(4 + length)
        }
        XCTAssertTrue(bytes.isEmpty)
        return fields
    }

    // MARK: Ed25519

    func testGeneratedEd25519IsStoredLikeAnImportedKey() async throws {
        let made = try await store.generateEd25519Key(name: "phone key")
        XCTAssertEqual(made.info.kind, .openSSH)
        XCTAssertTrue(made.publicKeyLine.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        XCTAssertTrue(made.publicKeyLine.hasSuffix(" phone key"))
        let fields = try wireFields(made.publicKeyLine)
        XCTAssertEqual(fields.first, Data("ssh-ed25519".utf8))
        XCTAssertEqual(fields.last?.count, 32)

        let maybeMaterial = try await store.keyMaterial(id: made.info.id)
        let material = try XCTUnwrap(maybeMaterial)
        XCTAssertTrue(CredentialStore.looksLikeOpenSSHKey(material.openSSH.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertFalse(OpenSSHKeyInfo.isEncrypted(material.openSSH))
        XCTAssertEqual(OpenSSHKeyInfo.cipherName(material.openSSH), "none")
        XCTAssertNil(material.passphrase)
        XCTAssertEqual(material.name, "phone key")
        let line = try await store.publicKeyLine(id: made.info.id)
        XCTAssertEqual(line, made.publicKeyLine)
        let listed = try await store.listKeys()
        XCTAssertEqual(listed, [made.info])
        let noDevice = try await store.deviceKey(id: made.info.id)
        XCTAssertNil(noDevice)

        try await store.deleteKey(id: made.info.id)
        let afterDelete = try await store.listKeys()
        XCTAssertEqual(afterDelete, [])
    }

    /// An imported key's public line comes from its clear header: viewable without a passphrase.
    func testImportedKeysShowTheirPublicKeyLine() async throws {
        let made = try await store.generateEd25519Key(name: "source")
        let source = try await store.keyMaterial(id: made.info.id)
        let text = try XCTUnwrap(source).openSSH
        let imported = try await store.importKey(name: "laptop", openSSH: text, passphrase: nil)
        let line = try await store.publicKeyLine(id: imported.id)
        XCTAssertEqual(line, made.publicKeyLine, "the comment stored in the file is kept")
        let missing = try await store.publicKeyLine(id: UUID())
        XCTAssertNil(missing)
    }

    // MARK: Device-bound keys

    func testStandInDeviceKeyRoundTrip() async throws {
        let made = try await store.generateDeviceKey(name: "enclave", requiresUserPresence: false,
                                                     backend: SoftwareEnclaveStandIn())
        XCTAssertEqual(made.info.kind, .enclaveStandIn(requiresUserPresence: false))
        XCTAssertTrue(made.info.kind.isDeviceBound)
        XCTAssertTrue(made.publicKeyLine.hasPrefix("ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABB"))
        XCTAssertTrue(made.publicKeyLine.hasSuffix(" enclave"))
        let fields = try wireFields(made.publicKeyLine)
        XCTAssertEqual(fields.count, 3)
        XCTAssertEqual(fields[0], Data("ecdsa-sha2-nistp256".utf8))
        XCTAssertEqual(fields[1], Data("nistp256".utf8))
        XCTAssertEqual(fields[2].count, 65)
        XCTAssertEqual(fields[2].first, 0x04, "uncompressed point")

        let maybeStored = try await store.deviceKey(id: made.info.id)
        let stored = try XCTUnwrap(maybeStored)
        XCTAssertEqual(stored.backend, .debugStandIn)
        XCTAssertEqual(stored.publicKeyLine, made.publicKeyLine)
        // The blob is the key: the public half derived from it is the one listed.
        let key = try P256.Signing.PrivateKey(rawRepresentation: stored.blob)
        XCTAssertEqual(fields[2], key.publicKey.x963Representation)

        let listed = try await store.listKeys()
        XCTAssertEqual(listed, [made.info])
        let material = try await store.keyMaterial(id: made.info.id)
        XCTAssertNil(material, "no OpenSSH text for a device-bound key")
        let line = try await store.publicKeyLine(id: made.info.id)
        XCTAssertEqual(line, made.publicKeyLine)

        let signer = try await store.deviceSigningKey(id: made.info.id, reason: "test")
        XCTAssertEqual(signer?.algorithm, "ecdsa-sha2-nistp256")
        let none = try await store.deviceSigningKey(id: UUID(), reason: "test")
        XCTAssertNil(none)

        try await store.deleteKey(id: made.info.id)
        let gone = try await store.deviceKey(id: made.info.id)
        XCTAssertNil(gone)
        XCTAssertEqual(try deviceItems(synchronizable: false), 0)
        let afterDelete = try await store.listKeys()
        XCTAssertEqual(afterDelete, [])
    }

    func testDeviceKeyRemembersAskEachTime() async throws {
        let made = try await store.generateDeviceKey(name: "touch", requiresUserPresence: true,
                                                     backend: SoftwareEnclaveStandIn())
        XCTAssertEqual(made.info.kind, .enclaveStandIn(requiresUserPresence: true))
        XCTAssertTrue(made.info.kind.requiresUserPresence)
        let stored = try await store.deviceKey(id: made.info.id)
        XCTAssertEqual(stored?.requiresUserPresence, true)
        let listed = try await store.listKeys()
        XCTAssertEqual(listed.first?.kind, .enclaveStandIn(requiresUserPresence: true))
    }

    /// The real enclave, only where there is one (not the Simulator).
    func testSecureEnclaveBackendWhereAvailable() async throws {
        guard SecureEnclaveBackend.isAvailable else { throw XCTSkip("no Secure Enclave on this device") }
        let made = try await store.generateDeviceKey(name: "real", requiresUserPresence: false, backend: SecureEnclaveBackend())
        XCTAssertEqual(made.info.kind, .secureEnclave(requiresUserPresence: false))
        let signer = try await store.deviceSigningKey(id: made.info.id, reason: "test")
        XCTAssertEqual(signer?.algorithm, "ecdsa-sha2-nistp256")
    }

    // MARK: Sync rule

    /// Device-bound keys are never offered to iCloud Keychain: not when made with sync
    /// on, not when sync is switched on, and switching back leaves them alone.
    /// Generated Ed25519 keys follow the switch like imported ones.
    func testDeviceKeysNeverSync() async throws {
        let standIn = SoftwareEnclaveStandIn()
        let first = try await store.generateDeviceKey(name: "a", requiresUserPresence: false, backend: standIn)
        let software = try await store.generateEd25519Key(name: "b")
        var counts = try await store.counts()
        XCTAssertEqual(counts.local, 1, "the Ed25519 key; device keys aren't in the sync switch's services")
        XCTAssertEqual(counts.synchronizable, 0)

        let on = try await store.setSynchronizes(true)
        XCTAssertEqual(on.copied, 1, "only the Ed25519 key moves")
        XCTAssertEqual(try deviceItems(synchronizable: true), 0)
        XCTAssertEqual(try deviceItems(synchronizable: false), 1)
        counts = try await store.counts()
        XCTAssertEqual(counts.synchronizable, 1)
        XCTAssertEqual(counts.local, 0)

        // Made while sync is on: the device key still stays here; a new Ed25519 key syncs.
        let second = try await store.generateDeviceKey(name: "c", requiresUserPresence: true, backend: standIn)
        let syncedSoftware = try await store.generateEd25519Key(name: "d")
        XCTAssertEqual(try deviceItems(synchronizable: true), 0)
        XCTAssertEqual(try deviceItems(synchronizable: false), 2)
        XCTAssertEqual(try CredentialStore.items(service: store.keyService, synchronizable: true).count, 2)
        let listed = try await store.listKeys()
        XCTAssertEqual(Set(listed.map(\.id)), [first.info.id, second.info.id, software.info.id, syncedSoftware.info.id])
        let signer = try await store.deviceSigningKey(id: first.info.id, reason: "test")
        XCTAssertNotNil(signer, "readable with sync on")

        // Deleting with sync on: a device key goes from here only (it was never anywhere else).
        try await store.deleteKey(id: first.info.id)
        XCTAssertEqual(try deviceItems(synchronizable: false), 1)

        let off = try await store.setSynchronizes(false)
        XCTAssertEqual(off.copied, 2, "the two Ed25519 keys get this-device copies")
        XCTAssertEqual(try deviceItems(synchronizable: true), 0)
        XCTAssertEqual(try deviceItems(synchronizable: false), 1)
        let afterOff = try await store.listKeys()
        XCTAssertTrue(afterOff.contains(second.info))
    }

    // MARK: Connecting

    /// A host on a device-bound key signs in with a key object, over SSH and for the
    /// mosh bootstrap alike, without asking for anything.
    @MainActor
    func testConnectorUsesTheDeviceKeyForBothCarriers() async throws {
        let made = try await store.generateDeviceKey(name: "enclave", requiresUserPresence: false,
                                                     backend: SoftwareEnclaveStandIn())
        let carriers = FakeCarriers()
        var asked = 0
        let connector = HostConnector(
            credentials: store,
            knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            carriers: carriers.connectors, canSaveSecrets: true,
            askHostKey: { _ in true }, askSecret: { _ in asked += 1; return nil })
        for carrier in [Carrier.ssh, .mosh] {
            let host = HostProfile(name: "h", hostname: "h.example.net", username: "u", auth: .key(id: made.info.id),
                                   carrier: carrier)
            _ = try await connector.connect(host, size: TerminalSize(cols: 80, rows: 24))
        }
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(carriers.calls.map(\.carrier), [.ssh, .mosh])
        for call in carriers.calls {
            guard case .signingKey(let key) = call.credential else { return XCTFail("expected a signing key, got \(call.credential)") }
            XCTAssertEqual(key.algorithm, "ecdsa-sha2-nistp256")
        }
    }

    @MainActor
    func testMissingKeyStillFailsClearly() async throws {
        let connector = HostConnector(
            credentials: store,
            knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            carriers: FakeCarriers().connectors, canSaveSecrets: true,
            askHostKey: { _ in true }, askSecret: { _ in nil })
        let host = HostProfile(name: "h", hostname: "h", username: "u", auth: .key(id: UUID()))
        do {
            _ = try await connector.connect(host, size: TerminalSize(cols: 80, rows: 24))
            XCTFail("expected missingKey")
        } catch let error as CredentialError {
            XCTAssertEqual(error, .missingKey)
            XCTAssertTrue(error.localizedDescription.contains("Secure Enclave key can't be brought over"))
        }
    }

    // MARK: Wording

    func testKindBadges() {
        XCTAssertNil(StoredKeyKind.openSSH.badge)
        XCTAssertFalse(StoredKeyKind.openSSH.isDeviceBound)
        XCTAssertEqual(StoredKeyKind.secureEnclave(requiresUserPresence: false).badge, "Secure Enclave \u{00B7} this device only")
        XCTAssertTrue(StoredKeyKind.enclaveStandIn(requiresUserPresence: false).badge?.contains("Simulated") == true)
        XCTAssertEqual(StoredKeyInfo(id: UUID(), name: "k", kind: .secureEnclave(requiresUserPresence: true)).menuTitle,
                       "k \u{00B7} Secure Enclave")
        XCTAssertEqual(StoredKeyInfo(id: UUID(), name: "k").menuTitle, "k")
    }

    func testDeletingADeviceKeyWarnsItCannotBeRecovered() {
        let none = KeyListView.deleteWarning(users: [], deviceBound: true)
        XCTAssertTrue(none.contains("can't be recovered"), none)
        XCTAssertTrue(KeyListView.deleteWarning(users: ["nas"], deviceBound: true).contains("nas uses it"))
        XCTAssertTrue(KeyListView.deleteWarning(users: ["nas", "pi"], deviceBound: true).contains("nas, pi use it"))

        let enclave = StoredKeyInfo(id: UUID(), name: "e", kind: .secureEnclave(requiresUserPresence: false))
        let request = KeyListView.deleteRequest(key: enclave, users: [], synced: true) {}
        XCTAssertTrue(request.message.contains("can't be recovered"))
        XCTAssertFalse(request.message.contains("iCloud"), "a device key never reaches other devices")
        XCTAssertEqual(request.confirmTitle, "Delete key")
        XCTAssertTrue(request.destructive)

        let ordinary = KeyListView.deleteRequest(key: StoredKeyInfo(id: UUID(), name: "o"), users: [], synced: true) {}
        XCTAssertTrue(ordinary.message.contains("iCloud Keychain"))
        XCTAssertEqual(ordinary.confirmTitle, "Delete key")
    }

    func testReleaseOnlyBackendsAndStandInLookup() {
        XCTAssertEqual(DeviceKeyBackends.backend(.secureEnclave)?.id, .secureEnclave)
        // Tests run a debug build: the stand-in is there (release builds return nil).
        XCTAssertEqual(DeviceKeyBackends.backend(.debugStandIn)?.id, .debugStandIn)
        XCTAssertEqual(DeviceKeyBackends.forGenerating?.id, SecureEnclaveBackend.isAvailable ? .secureEnclave : .debugStandIn)
    }
}
