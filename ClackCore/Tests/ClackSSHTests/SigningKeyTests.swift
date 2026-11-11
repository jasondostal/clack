import CryptoKit
import Foundation
import ClackTransport
import NIOCore
import NIOSSH
import XCTest
@testable import ClackSSH

/// Key generation and `Credential.signingKey`: the file and public-key-line encodings,
/// checked against ssh-keygen, and logins with key objects against the in-process server
/// and a real OpenSSH sshd (tools/test-sshd). ecdsa-sha2-nistp256 is what a Secure
/// Enclave key signs as, so a software P-256 key proves that path; a real enclave key
/// is tried too when this Mac lets a test process make one.
final class SigningKeyTests: XCTestCase {
    private func writeTemp(_ text: String, name: String) throws -> String {
        let path = try Tools.tempDirectory().appendingPathComponent(name).path
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        _ = try Tools.run("/bin/chmod", ["600", path])
        return path
    }

    private func keyPart(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").prefix(2).joined(separator: " ")
    }

    // MARK: Encodings

    /// Our writer, fed ssh-keygen's own key, comment and check word, reproduces its file byte for byte.
    func testEd25519FileMatchesSshKeygenByteForByte() throws {
        let generated = try Tools.generateKey(type: "ed25519")
        var section = try PrivateKeyParser.Container(text: generated.privateKey).privateSection
        let check = try XCTUnwrap(section.readInteger(as: UInt32.self))
        _ = section.readInteger(as: UInt32.self)
        XCTAssertEqual(section.readSSHStringValue(), "ssh-ed25519")
        _ = section.readSSHBytes()
        let secret = try XCTUnwrap(section.readSSHBytes())
        let comment = try XCTUnwrap(section.readSSHStringValue())
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32))
        XCTAssertEqual(SSHKeyFormat.openSSHPrivateKey(ed25519: key, comment: comment, checkInt: check), generated.privateKey)
    }

    /// A generated key is a file OpenSSH reads, and its public line is the one OpenSSH derives.
    func testGeneratedEd25519IsReadByOpenSSH() throws {
        try Tools.requireSSHKeygen()
        let generated = SSHKeyFormat.generateEd25519(comment: "clack@phone")
        XCTAssertTrue(generated.publicKeyLine.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI"))
        XCTAssertTrue(generated.publicKeyLine.hasSuffix(" clack@phone"))
        let path = try writeTemp(generated.privateKeyOpenSSH, name: "id_ed25519")
        let derived = try Tools.run("/usr/bin/ssh-keygen", ["-y", "-f", path])
        XCTAssertEqual(keyPart(derived), keyPart(generated.publicKeyLine))
        XCTAssertEqual(try PrivateKeyParser.publicKeyLine(openSSH: generated.privateKeyOpenSSH, passphrase: nil),
                       keyPart(generated.publicKeyLine))
        XCTAssertEqual(try SSHKeyFormat.publicKeyLine(openSSH: generated.privateKeyOpenSSH, fallbackComment: "other"),
                       generated.publicKeyLine, "the comment stored in the file wins")
        XCTAssertEqual(try SSHKeyFormat.fingerprint(publicKeyLine: generated.publicKeyLine),
                       try Tools.keygenFingerprint(ofPublicKeyLine: generated.publicKeyLine))
        XCTAssertNotEqual(SSHKeyFormat.generateEd25519(comment: "x").privateKeyOpenSSH,
                          SSHKeyFormat.generateEd25519(comment: "x").privateKeyOpenSSH)
    }

    /// The P-256 line is RFC 5656: string "ecdsa-sha2-nistp256", string "nistp256",
    /// string Q (uncompressed point), and ssh-keygen fingerprints it the same.
    func testP256PublicKeyLineEncoding() throws {
        let key = P256.Signing.PrivateKey()
        let signing = SSHSigningKey(p256: key)
        XCTAssertEqual(signing.algorithm, "ecdsa-sha2-nistp256")
        var expected = Data()
        expected.appendSSHString(Data("ecdsa-sha2-nistp256".utf8))
        expected.appendSSHString(Data("nistp256".utf8))
        expected.appendSSHString(key.publicKey.x963Representation)
        XCTAssertEqual(signing.publicKeyBlob, expected)
        XCTAssertEqual(key.publicKey.x963Representation.count, 65)

        let line = signing.publicKeyLine(comment: "Secure Enclave key")
        XCTAssertEqual(line, "ecdsa-sha2-nistp256 " + expected.base64EncodedString() + " Secure Enclave key")
        XCTAssertTrue(line.hasPrefix("ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABB"))
        try Tools.requireSSHKeygen()
        XCTAssertEqual(signing.fingerprint, try Tools.keygenFingerprint(ofPublicKeyLine: line))
        XCTAssertEqual(try NIOSSHPublicKey(openSSHPublicKey: keyPart(line)), NIOSSHPrivateKey(p256Key: key).publicKey)
    }

    /// Imported keys: the public line comes from the clear header, encrypted or not.
    func testPublicKeyLineOfImportedKeys() throws {
        for (type, bits) in [("ed25519", nil), ("ecdsa", 256), ("ecdsa", 384)] as [(String, Int?)] {
            let plain = try Tools.generateKey(type: type, bits: bits)
            XCTAssertEqual(try SSHKeyFormat.publicKeyLine(openSSH: plain.privateKey, fallbackComment: "name"),
                           plain.publicKey.trimmingCharacters(in: .whitespacesAndNewlines), type)
            let locked = try Tools.generateKey(type: type, bits: bits, passphrase: "pp", rounds: 4)
            let line = try SSHKeyFormat.publicKeyLine(openSSH: locked.privateKey, fallbackComment: "laptop key")
            XCTAssertEqual(line, keyPart(locked.publicKey) + " laptop key", "encrypted: the fallback comment")
        }
        XCTAssertThrowsError(try SSHKeyFormat.publicKeyLine(openSSH: "ssh-ed25519 AAAA", fallbackComment: nil))
    }

    func testCommentsCannotBreakAnAuthorizedKeysLine() {
        let blob = Data([0, 0, 0, 1, 0x61])
        XCTAssertEqual(SSHKeyFormat.publicKeyLine(algorithm: "t", blob: blob, comment: "a\nb\tc\r"), "t AAAAAWE= a b c")
        XCTAssertEqual(SSHKeyFormat.publicKeyLine(algorithm: "t", blob: blob, comment: " \n "), "t AAAAAWE=")
        XCTAssertEqual(SSHKeyFormat.publicKeyLine(algorithm: "t", blob: blob, comment: nil), "t AAAAAWE=")
        let file = SSHKeyFormat.openSSHPrivateKey(ed25519: .init(), comment: "two\nlines")
        XCTAssertTrue(try SSHKeyFormat.publicKeyLine(openSSH: file, fallbackComment: nil).hasSuffix(" two lines"))
    }

    // MARK: Logins, in process

    private func inProcessRun(_ server: InProcessSSHServer, _ credential: Credential) async throws -> SSHCommandResult {
        let profile = HostProfile(name: "local", hostname: "127.0.0.1", port: server.port, username: server.username, auth: .password)
        return try await withTimeout(20, "exec") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: acceptAnyHostKey(), command: "split")
        }
    }

    func testP256SigningKeyLogsInInProcess() async throws {
        let key = SSHSigningKey(p256: P256.Signing.PrivateKey())
        let server = try await InProcessSSHServer.start(
            authorizedKey: try NIOSSHPublicKey(openSSHPublicKey: keyPart(key.publicKeyLine(comment: nil))))
        defer { Task { await server.stop() } }
        let result = try await inProcessRun(server, .signingKey(key))
        XCTAssertEqual(result.exitStatus, 3)

        let stranger = SSHSigningKey(p256: P256.Signing.PrivateKey())
        do {
            _ = try await inProcessRun(server, .signingKey(stranger))
            XCTFail("an unauthorized key must not log in")
        } catch TransportError.authFailed(let message) {
            XCTAssertTrue(message.contains("rejected the key"), message)
        }
    }

    private struct ForeignKey: SigningKey { var algorithm: String { "sk-ecdsa-sha2-nistp256@openssh.com" } }

    func testUnknownSigningKeyTypeIsRefusedBeforeConnecting() async throws {
        // Port 9 (discard) on loopback: nothing is listening, so reaching the network would fail differently.
        let profile = HostProfile(name: "x", hostname: "127.0.0.1", port: 9, username: "u", auth: .password)
        await assertThrows(.authFailed("This kind of key (sk-ecdsa-sha2-nistp256@openssh.com) can't be used for SSH.")) {
            _ = try await SSHCommand.run(host: profile, credential: .signingKey(ForeignKey()), knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "true")
        }
    }

    /// The real enclave, when this machine has one and lets a test process use it.
    func testSecureEnclaveKeyLogsInInProcess() async throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave here") }
        let enclaveKey: SecureEnclave.P256.Signing.PrivateKey
        do { enclaveKey = try SecureEnclave.P256.Signing.PrivateKey() } catch {
            throw XCTSkip("the Secure Enclave refused a key to this process: \(error)")
        }
        // The opaque blob reloads into the same key (that is what the app keeps).
        let reloaded = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: enclaveKey.dataRepresentation)
        let key = SSHSigningKey(secureEnclaveP256: reloaded)
        XCTAssertEqual(key.algorithm, "ecdsa-sha2-nistp256")
        XCTAssertEqual(key.publicKeyBlob, SSHSigningKey(secureEnclaveP256: enclaveKey).publicKeyBlob)
        let server = try await InProcessSSHServer.start(
            authorizedKey: try NIOSSHPublicKey(openSSHPublicKey: keyPart(key.publicKeyLine(comment: nil))))
        defer { Task { await server.stop() } }
        let result = try await inProcessRun(server, .signingKey(key))
        XCTAssertEqual(result.exitStatus, 3)
    }

    // MARK: Logins, real OpenSSH

    private func openSSHRun(_ sshd: ScratchSSHD, _ credential: Credential, command: String) async throws -> SSHCommandResult {
        let profile = sshd.profile()
        return try await withTimeout(30, "exec on OpenSSH") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: acceptAnyHostKey(), command: command)
        }
    }

    /// ecdsa-sha2-nistp256 publickey auth against OpenSSH, with the line we encode in its
    /// authorized_keys: what an enclave key does, minus the enclave.
    func testP256SigningKeyLogsInToOpenSSH() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let key = SSHSigningKey(p256: P256.Signing.PrivateKey())
        try sshd.authorize(key.publicKeyLine(comment: "clack p256 test"))
        let result = try await openSSHRun(sshd, .signingKey(key), command: "echo p256-ok")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "p256-ok\n")
        XCTAssertEqual(result.exitStatus, 0)

        let stranger = SSHSigningKey(p256: P256.Signing.PrivateKey())
        do {
            _ = try await openSSHRun(sshd, .signingKey(stranger), command: "true")
            XCTFail("OpenSSH must refuse a key that isn't in authorized_keys")
        } catch TransportError.authFailed(let message) {
            XCTAssertTrue(message.contains("rejected the key"), message)
        }
    }

    /// A generated Ed25519 key, stored and used exactly like an imported one (OpenSSH text).
    func testGeneratedEd25519LogsInToOpenSSH() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let generated = SSHKeyFormat.generateEd25519(comment: "clack generated")
        try sshd.authorize(generated.publicKeyLine)
        let result = try await openSSHRun(sshd, .privateKey(openSSH: generated.privateKeyOpenSSH, passphrase: nil),
                                          command: "echo ed-ok")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "ed-ok\n")
    }

    func testSecureEnclaveKeyLogsInToOpenSSH() async throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave here") }
        let enclaveKey: SecureEnclave.P256.Signing.PrivateKey
        do { enclaveKey = try SecureEnclave.P256.Signing.PrivateKey() } catch {
            throw XCTSkip("the Secure Enclave refused a key to this process: \(error)")
        }
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let key = SSHSigningKey(secureEnclaveP256: enclaveKey)
        try sshd.authorize(key.publicKeyLine(comment: "clack enclave test"))
        let result = try await openSSHRun(sshd, .signingKey(key), command: "echo enclave-ok")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "enclave-ok\n")
    }
}
