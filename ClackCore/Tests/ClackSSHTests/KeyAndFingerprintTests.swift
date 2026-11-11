import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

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

    /// 64 rounds was refused under Citadel's KDF; our bcrypt_pbkdf has no such limit.
    func testEd25519ManyBcryptRounds() throws {
        let key = try Tools.generateKey(type: "ed25519", passphrase: "pw", rounds: 64)
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "pw"), publicLine(key.publicKey))
    }

    /// A key file claiming absurd work is refused up front instead of hanging the app.
    func testAbsurdBcryptRoundsAreRefused() throws {
        let key = try Tools.generateKey(type: "ed25519", passphrase: "pw", rounds: 16)
        let patched = try Self.settingBcryptRounds(of: key.privateKey, to: 1_000_000)
        assertParseFails(patched, passphrase: "pw", containing: "1000000 bcrypt rounds")
    }

    func testECDSAUnencrypted() throws {
        for bits in [256, 384, 521] {
            let key = try Tools.generateKey(type: "ecdsa", bits: bits)
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), publicLine(key.publicKey), "P-\(bits)")
        }
    }

    func testECDSAEncrypted() throws {
        for bits in [256, 384, 521] {
            let key = try Tools.generateKey(type: "ecdsa", bits: bits, passphrase: "ecdsa pass", rounds: 4)
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "ecdsa pass"), publicLine(key.publicKey), "P-\(bits)")
            assertParseFails(key.privateKey, passphrase: "wrong", containing: "wrong passphrase")
        }
    }

    /// Every cipher `ssh-keygen -Z` offers except chacha20-poly1305 and 3des.
    func testEveryKeyFileCipher() throws {
        for cipher in OpenSSHKeyCipher.supportedNames {
            let key = try Tools.generateKey(type: "ed25519", passphrase: "pw-\(cipher)", rounds: 2, cipher: cipher)
            XCTAssertEqual(try PrivateKeyParser.Container(text: key.privateKey).cipher, cipher)
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "pw-\(cipher)"), publicLine(key.publicKey), cipher)
            assertParseFails(key.privateKey, passphrase: "nope", containing: "wrong passphrase")
        }
        let chacha = try Tools.generateKey(type: "ed25519", passphrase: "pw", rounds: 2, cipher: "chacha20-poly1305@openssh.com")
        assertParseFails(chacha.privateKey, passphrase: "pw", containing: "chacha20-poly1305@openssh.com, which is not supported")
    }

    /// A flipped ciphertext bit must not yield a key: GCM rejects it, CTR fails the check words.
    func testTamperedEncryptedKeyIsRejected() throws {
        for cipher in ["aes256-ctr", "aes256-gcm@openssh.com"] {
            let key = try Tools.generateKey(type: "ed25519", passphrase: "pw", rounds: 2, cipher: cipher)
            let tampered = try Self.flippingFirstPrivateByte(of: key.privateKey)
            XCTAssertThrowsError(try PrivateKeyParser.parse(openSSH: tampered, passphrase: "pw"), cipher)
        }
    }

    func testUnsupportedKeysFailWithClearMessages() throws {
        // RSA keys are supported now (RSAKeyTests); short ones are not.
        let rsa = try Tools.generateKey(type: "rsa", bits: 1024)
        assertParseFails(rsa.privateKey, passphrase: nil, containing: "at least 2048")
        let dsa = try? Tools.generateKey(type: "dsa")  // OpenSSH 10 can't make DSA keys any more
        if let dsa { assertParseFails(dsa.privateKey, passphrase: nil, containing: "Unsupported private key type ssh-dss") }

        assertParseFails("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n", passphrase: nil, containing: "PEM")
        assertParseFails("hello", passphrase: nil, containing: "Not an OpenSSH private key")
    }

    func testLocaleEnvironmentPicksLangAndLCOnly() {
        let picked = SSHOptions.localeEnvironment(["LANG": "en_US.UTF-8", "LC_CTYPE": "UTF-8", "LC_EMPTY": "", "PATH": "/bin", "LANGUAGE": "en"])
        XCTAssertEqual(picked, ["LANG": "en_US.UTF-8", "LC_CTYPE": "UTF-8"])
    }

    // MARK: Key file surgery (for the tests above)

    private static func keyBlob(_ text: String) throws -> [UInt8] {
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return [UInt8](try XCTUnwrap(Data(base64Encoded: body)))
    }

    private static func keyText(_ blob: [UInt8]) -> String {
        let base64 = Data(blob).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(base64)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    /// Offsets of the length-prefixed fields after the 15-byte magic.
    private static func fieldOffsets(_ blob: [UInt8]) -> [Int] {
        var offsets: [Int] = []
        var i = 15
        // cipher, kdf, kdfoptions, then uint32 count, then public blob, private section.
        for field in 0..<5 {
            if field == 3 { offsets.append(i); i += 4; continue }
            offsets.append(i)
            let n = Int(blob[i]) << 24 | Int(blob[i + 1]) << 16 | Int(blob[i + 2]) << 8 | Int(blob[i + 3])
            i += 4 + n
        }
        offsets.append(i)
        return offsets
    }

    private static func settingBcryptRounds(of text: String, to rounds: UInt32) throws -> String {
        var blob = try keyBlob(text)
        let kdfOptions = fieldOffsets(blob)[2]
        let saltLength = Int(blob[kdfOptions + 7])
        let roundsAt = kdfOptions + 4 + 4 + saltLength
        for k in 0..<4 { blob[roundsAt + k] = UInt8(rounds >> (24 - 8 * UInt32(k)) & 0xFF) }
        return keyText(blob)
    }

    private static func flippingFirstPrivateByte(of text: String) throws -> String {
        var blob = try keyBlob(text)
        let privateSection = fieldOffsets(blob)[5]
        blob[privateSection + 4] ^= 0x01
        return keyText(blob)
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
        let profile = HostProfile(name: "x", hostname: "clack-test.invalid", username: "nobody", auth: .password)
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
