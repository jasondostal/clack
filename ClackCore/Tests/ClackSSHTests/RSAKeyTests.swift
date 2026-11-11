import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// RSA private keys in every accepted form, checked against ssh-keygen: OpenSSH files
/// (plain and encrypted), PEM (PKCS#1, plain and encrypted), PKCS#8, the conversion
/// the app stores, and the size floor. All keys are made by ssh-keygen at test time.
final class RSAKeyTests: XCTestCase {
    private func keyPart(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").prefix(2).joined(separator: " ")
    }

    private func assertFails(_ text: String, passphrase: String?, containing fragment: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PrivateKeyParser.parse(openSSH: text, passphrase: passphrase), file: file, line: line) { error in
            let message = (error as? PrivateKeyParser.Failure)?.message ?? "\(error)"
            XCTAssertTrue(message.contains(fragment), "message was: \(message)", file: file, line: line)
        }
    }

    private func writeTemp(_ text: String) throws -> String {
        let path = try Tools.tempDirectory().appendingPathComponent("key").path
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        _ = try Tools.run("/bin/chmod", ["600", path])
        return path
    }

    // MARK: OpenSSH format

    func testOpenSSHRSAKeysOfEverySize() throws {
        for bits in [2048, 3072, 4096] {
            let key = try Tools.generateKey(type: "rsa", bits: bits)
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), keyPart(key.publicKey), "\(bits)")
            XCTAssertEqual(SSHKeyFormat.describe(privateKey: key.privateKey), .init(algorithm: "ssh-rsa", bits: bits))
            XCTAssertEqual(SSHKeyFormat.describe(privateKey: key.privateKey)?.label, "RSA \(bits)")
        }
    }

    /// The public key line and SHA256 fingerprint shown in the app are ssh-keygen's.
    func testPublicLineAndFingerprintMatchSshKeygen() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 3072)
        let line = try SSHKeyFormat.publicKeyLine(openSSH: key.privateKey, fallbackComment: "other")
        XCTAssertEqual(line, key.publicKey.trimmingCharacters(in: .whitespacesAndNewlines), "the stored comment wins")
        XCTAssertTrue(line.hasPrefix("ssh-rsa AAAAB3NzaC1yc2E"))
        XCTAssertEqual(try SSHKeyFormat.fingerprint(publicKeyLine: line), try Tools.keygenFingerprint(ofPublicKeyLine: line))
        // The key object's own encoding agrees (it is what goes on the wire).
        XCTAssertEqual(String(openSSHPublicKey: try PrivateKeyParser.parse(openSSH: key.privateKey, passphrase: nil).publicKey),
                       keyPart(key.publicKey))
    }

    func testEncryptedOpenSSHRSAKey() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 2048, passphrase: "rsa pass", rounds: 4)
        XCTAssertTrue(SSHKeyFormat.isEncrypted(privateKey: key.privateKey))
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "rsa pass"), keyPart(key.publicKey))
        assertFails(key.privateKey, passphrase: "wrong", containing: "wrong passphrase")
        assertFails(key.privateKey, passphrase: nil, containing: "passphrase is required")
        // Readable without the passphrase: the public line and the size.
        XCTAssertEqual(keyPart(try SSHKeyFormat.publicKeyLine(openSSH: key.privateKey, fallbackComment: nil)), keyPart(key.publicKey))
        XCTAssertEqual(SSHKeyFormat.describe(privateKey: key.privateKey)?.bits, 2048)
    }

    func testRSAKeysUnder2048BitsAreRefused() throws {
        let small = try Tools.generateKey(type: "rsa", bits: 1024)
        assertFails(small.privateKey, passphrase: nil, containing: "only 1024 bits; Clack needs at least 2048")
        let smallPEM = try Tools.generateKey(type: "rsa", bits: 1024, format: "PEM")
        assertFails(smallPEM.privateKey, passphrase: nil, containing: "at least 2048")
        for text in [small.privateKey, smallPEM.privateKey] {
            XCTAssertThrowsError(try SSHKeyFormat.prepareForImport(text, passphrase: nil, comment: "k")) { error in
                XCTAssertTrue("\(error)".contains("only 1024 bits"), "\(error)")
            }
        }
        // Before any passphrase is asked for: the size is in the clear.
        let smallEncrypted = try Tools.generateKey(type: "rsa", bits: 1024, passphrase: "pw", rounds: 2)
        assertFails(smallEncrypted.privateKey, passphrase: nil, containing: "at least 2048")
    }

    // MARK: PEM and PKCS#8

    func testPEMRSAKeyUnencrypted() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 2048, format: "PEM")
        XCTAssertTrue(key.privateKey.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"))
        XCTAssertTrue(SSHKeyFormat.looksLikePrivateKey(key.privateKey))
        XCTAssertFalse(SSHKeyFormat.isEncrypted(privateKey: key.privateKey))
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), keyPart(key.publicKey))
        XCTAssertEqual(SSHKeyFormat.describe(privateKey: key.privateKey)?.label, "RSA 2048")
    }

    /// `ssh-keygen -m PEM -N pass` encrypts the old OpenSSL way (Proc-Type, DEK-Info AES-128-CBC).
    func testPEMRSAKeyEncrypted() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 2048, passphrase: "pem pass", format: "PEM")
        XCTAssertTrue(key.privateKey.contains("Proc-Type: 4,ENCRYPTED"))
        XCTAssertTrue(key.privateKey.contains("DEK-Info: AES-128-CBC,"))
        XCTAssertTrue(SSHKeyFormat.isEncrypted(privateKey: key.privateKey))
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: "pem pass"), keyPart(key.publicKey))
        assertFails(key.privateKey, passphrase: "wrong", containing: "wrong passphrase")
        assertFails(key.privateKey, passphrase: nil, containing: "passphrase is required")
    }

    /// Other ciphers of the traditional format, made with openssl when this machine has it.
    func testPEMRSAKeyOtherLegacyCiphers() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl") else { throw XCTSkip("needs /usr/bin/openssl") }
        let plain = try Tools.generateKey(type: "rsa", bits: 2048, format: "PEM")
        for (flag, name) in [("-aes256", "AES-256-CBC"), ("-aes192", "AES-192-CBC"), ("-des3", "DES-EDE3-CBC")] {
            let out = try Tools.tempDirectory().appendingPathComponent("enc.pem").path
            _ = try Tools.run("/usr/bin/openssl", ["rsa", "-in", plain.path, flag, "-passout", "pass:legacy pw", "-out", out])
            let text = try String(contentsOfFile: out, encoding: .utf8)
            guard text.contains("DEK-Info: \(name),") else {
                throw XCTSkip("this openssl writes PKCS#8 instead of the traditional format")
            }
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: text, passphrase: "legacy pw"), keyPart(plain.publicKey), name)
            assertFails(text, passphrase: "nope", containing: "wrong passphrase")
        }
    }

    func testPKCS8RSAKey() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 3072, format: "PKCS8")
        XCTAssertTrue(key.privateKey.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: key.privateKey, passphrase: nil), keyPart(key.publicKey))
    }

    func testUnsupportedPEMFormsFailClearly() throws {
        // ssh-keygen won't write an encrypted PKCS#8 file; the armour alone decides.
        assertFails("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n",
                    passphrase: "pw", containing: "Encrypted PKCS#8 keys")
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl") {
            let plain = try Tools.generateKey(type: "rsa", bits: 2048, format: "PEM")
            let out = try Tools.tempDirectory().appendingPathComponent("p8.pem").path
            _ = try Tools.run("/usr/bin/openssl", ["pkcs8", "-topk8", "-in", plain.path, "-v2", "aes-256-cbc",
                                                   "-passout", "pass:pw", "-out", out])
            assertFails(try String(contentsOfFile: out, encoding: .utf8), passphrase: "pw", containing: "Encrypted PKCS#8 keys")
        }
        let ec = try Tools.generateKey(type: "ecdsa", bits: 256, format: "PEM")
        assertFails(ec.privateKey, passphrase: nil, containing: "only RSA keys can be read in PEM form")
        let ecPKCS8 = try Tools.generateKey(type: "ecdsa", bits: 256, format: "PKCS8")
        assertFails(ecPKCS8.privateKey, passphrase: nil, containing: "Only RSA keys can be read from a PKCS#8 file")
        assertFails("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n", passphrase: nil, containing: "PEM")
        assertFails("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n", passphrase: nil, containing: "incomplete")
        assertFails("-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n", passphrase: nil, containing: "not a private key")
    }

    // MARK: Import (what the app stores)

    /// A PEM key is stored as an OpenSSH file that OpenSSH itself reads, holding the same key.
    func testPEMImportBecomesAnOpenSSHKeyOpenSSHReads() throws {
        for (format, passphrase) in [("PEM", ""), ("PEM", "import pw"), ("PKCS8", "")] {
            let key = try Tools.generateKey(type: "rsa", bits: 2048, passphrase: passphrase, format: format)
            if !passphrase.isEmpty {
                XCTAssertThrowsError(try SSHKeyFormat.prepareForImport(key.privateKey, passphrase: nil, comment: "laptop")) { error in
                    XCTAssertTrue("\(error)".contains("enter its passphrase"), "\(error)")
                }
            }
            let imported = try SSHKeyFormat.prepareForImport(key.privateKey, passphrase: passphrase, comment: "laptop rsa")
            XCTAssertTrue(imported.converted)
            XCTAssertNil(imported.passphrase, "stored unencrypted, like a key made on the device")
            XCTAssertEqual(imported.description, .init(algorithm: "ssh-rsa", bits: 2048))
            XCTAssertTrue(imported.openSSH.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"))
            let derived = try Tools.run("/usr/bin/ssh-keygen", ["-y", "-f", try writeTemp(imported.openSSH)])
            XCTAssertEqual(keyPart(derived), keyPart(key.publicKey), "\(format) \(passphrase)")
            XCTAssertEqual(try SSHKeyFormat.publicKeyLine(openSSH: imported.openSSH, fallbackComment: nil),
                           keyPart(key.publicKey) + " laptop rsa")
            XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: imported.openSSH, passphrase: nil), keyPart(key.publicKey))
        }
    }

    /// An OpenSSH key is kept exactly as pasted, passphrase and all.
    func testOpenSSHImportIsKeptAsIs() throws {
        let key = try Tools.generateKey(type: "rsa", bits: 2048, passphrase: "pw", rounds: 2)
        let imported = try SSHKeyFormat.prepareForImport(key.privateKey, passphrase: "pw", comment: "ignored")
        XCTAssertFalse(imported.converted)
        XCTAssertEqual(imported.openSSH, key.privateKey.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
        XCTAssertEqual(imported.passphrase, "pw")
        XCTAssertEqual(imported.description.label, "RSA 2048")
        let ed = try Tools.generateKey(type: "ed25519")
        XCTAssertEqual(try SSHKeyFormat.prepareForImport(ed.privateKey, passphrase: nil, comment: "x").description.label, "Ed25519")
        XCTAssertFalse(SSHKeyFormat.looksLikePrivateKey(ed.publicKey))
    }

    /// The RSA writer, fed ssh-keygen's own numbers, comment and check word, reproduces its
    /// file byte for byte (as the Ed25519 one does).
    func testRSAFileMatchesSshKeygenByteForByte() throws {
        let generated = try Tools.generateKey(type: "rsa", bits: 2048)
        var section = try PrivateKeyParser.Container(text: generated.privateKey).privateSection
        let check = try XCTUnwrap(section.readInteger(as: UInt32.self))
        _ = section.readInteger(as: UInt32.self)
        XCTAssertEqual(section.readSSHStringValue(), "ssh-rsa")
        let components = try RSAKeyComponents.readOpenSSH(&section)
        let comment = try XCTUnwrap(section.readSSHStringValue())
        XCTAssertEqual(components.openSSHPrivateKey(comment: comment, checkInt: check), generated.privateKey)
    }
}
