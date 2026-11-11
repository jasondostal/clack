import Foundation
import SpliceTransport
import XCTest
@testable import SpliceSSH

/// Offline: private key parsing and host key fingerprints, checked against ssh-keygen.
final class KeyAndFingerprintTests: XCTestCase {
    private func publicLine(_ pub: String) -> String {
        pub.split(separator: " ").prefix(2).joined(separator: " ")
    }

    private func assertParseFails(_ text: String, passphrase: String?, containing fragment: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PrivateKeyParser.parse(openSSH: text, passphrase: passphrase), file: file, line: line) { error in
            guard let failure = error as? PrivateKeyParser.Failure else {
                return XCTFail("unexpected error \(error)", file: file, line: line)
            }
            XCTAssertTrue(failure.message.contains(fragment), "message was: \(failure.message)", file: file, line: line)
        }
    }

    func testEd25519Unencrypted() throws {
        let key = try Tools.generateKey(type: "ed25519")
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), publicLine(key.publicKey))
    }

    func testEd25519Encrypted() throws {
        let key = try Tools.generateKey(type: "ed25519", passphrase: "correct horse")
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "correct horse"), publicLine(key.publicKey))
        assertParseFails(key.privateKey, passphrase: "wrong", containing: "wrong passphrase")
        assertParseFails(key.privateKey, passphrase: nil, containing: "passphrase is required")
    }

    func testEd25519TooManyBcryptRoundsIsExplained() throws {
        let key = try Tools.generateKey(type: "ed25519", passphrase: "pw", rounds: 64)
        assertParseFails(key.privateKey, passphrase: "pw", containing: "bcrypt rounds")
    }

    func testECDSAUnencrypted() throws {
        for bits in [256, 384, 521] {
            let key = try Tools.generateKey(type: "ecdsa", bits: bits)
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), publicLine(key.publicKey), "P-\(bits)")
        }
    }

    func testUnsupportedKeysFailWithClearMessages() throws {
        let rsa = try Tools.generateKey(type: "rsa", bits: 2048)
        assertParseFails(rsa.privateKey, passphrase: nil, containing: "RSA keys are not supported")

        let ecdsaEncrypted = try Tools.generateKey(type: "ecdsa", passphrase: "pw")
        assertParseFails(ecdsaEncrypted.privateKey, passphrase: "pw", containing: "ECDSA keys are not supported")

        assertParseFails("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n", passphrase: nil, containing: "PEM")
        assertParseFails("hello", passphrase: nil, containing: "Not an OpenSSH private key")
    }

    /// The fingerprint format must match `ssh-keygen -lf` byte for byte.
    func testFingerprintMatchesSSHKeygen() throws {
        for (type, bits) in [("ed25519", nil), ("ecdsa", 256), ("ecdsa", 384), ("ecdsa", 521)] as [(String, Int?)] {
            let key = try Tools.generateKey(type: type, bits: bits)
            let ours = try HostKey(openSSHPublicKey: key.publicKey)
            XCTAssertEqual(ours.fingerprint, try Tools.keygenFingerprint(ofPublicKeyLine: key.publicKey), "\(type) \(bits ?? 0)")
            XCTAssertEqual(ours.algorithm, String(key.publicKey.split(separator: " ")[0]))
        }
    }

    // MARK: Connect-time failures that need no server

    func testBadKeyFailsAuthBeforeConnecting() async {
        let profile = HostProfile(name: "x", hostname: "splice-test.invalid", username: "nobody", auth: .password)
        await assertThrows(.authFailed("Not an OpenSSH private key (missing BEGIN OPENSSH PRIVATE KEY).")) {
            _ = try await SSHTransport.connect(
                host: profile, credential: .privateKey(openSSH: "nope", passphrase: nil),
                size: TerminalSize(cols: 80, rows: 24), knownHostKey: nil, validateHostKey: acceptAnyHostKey()
            )
        }
    }

    func testRefusedPortIsConnectFailed() async throws {
        // Grab a free port, then close it so the connect is refused.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) } }
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        close(fd)

        let profile = HostProfile(name: "x", hostname: "127.0.0.1", port: port, username: "nobody", auth: .password)
        do {
            _ = try await SSHTransport.connect(
                host: profile, credential: .password("x"), size: TerminalSize(cols: 80, rows: 24),
                knownHostKey: nil, validateHostKey: acceptAnyHostKey()
            )
            XCTFail("connect should fail")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("127.0.0.1:\(port)"), message)
            XCTAssertTrue(message.lowercased().contains("refused"), message)
        } catch {
            XCTFail("expected connectFailed, got \(error)")
        }
    }
}
