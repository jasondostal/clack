import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// RSA user keys against a real OpenSSH sshd (tools/test-sshd, started per test): OpenSSH
/// checks our rsa-sha2-512 and rsa-sha2-256 signatures, and refuses nothing we send. Keys
/// are made by ssh-keygen at test time.
final class OpenSSHRSATests: XCTestCase {
    private func run(_ sshd: ScratchSSHD, _ credential: Credential, command: String = "echo rsa-ok") async throws -> SSHCommandResult {
        let profile = sshd.profile()
        return try await withTimeout(30, "exec on OpenSSH") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: acceptAnyHostKey(), command: command)
        }
    }

    private func authorizedKey(_ sshd: ScratchSSHD, bits: Int = 3072, passphrase: String = "", format: String? = nil) throws -> Credential {
        let key = try Tools.generateKey(type: "rsa", bits: bits, passphrase: passphrase, rounds: passphrase.isEmpty ? nil : 4, format: format)
        try sshd.authorize(key.publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
        return .privateKey(openSSH: key.privateKey, passphrase: passphrase.isEmpty ? nil : passphrase)
    }

    /// OpenSSH lists rsa-sha2-512 in server-sig-algs; that is what we sign with.
    func testRSAKeyLogsIn() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let result = try await run(sshd, try authorizedKey(sshd))
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "rsa-ok\n")
        let encrypted = try await run(sshd, try authorizedKey(sshd, bits: 2048, passphrase: "rsa pw"))
        XCTAssertEqual(encrypted.exitStatus, 0)
        let pem = try await run(sshd, try authorizedKey(sshd, bits: 2048, format: "PEM"))
        XCTAssertEqual(pem.exitStatus, 0)
    }

    /// A server that only takes rsa-sha2-256 says so in server-sig-algs, and gets a SHA-256 signature.
    func testServerThatOnlyTakesSHA256() async throws {
        let sshd = try ScratchSSHD.start(extraConfig: "PubkeyAcceptedAlgorithms rsa-sha2-256")
        defer { sshd.stop() }
        let result = try await run(sshd, try authorizedKey(sshd))
        XCTAssertEqual(result.exitStatus, 0)
        let log = try String(contentsOf: sshd.dir.appendingPathComponent("sshd.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("Accepted publickey"), log)
    }

    /// A server that would only take SHA-1 ssh-rsa: refused on our side, with a reason.
    func testServerThatOnlyTakesSHA1IsRefused() async throws {
        let sshd = try ScratchSSHD.start(extraConfig: "PubkeyAcceptedAlgorithms ssh-rsa")
        defer { sshd.stop() }
        let credential = try authorizedKey(sshd)
        await assertThrows(.authFailed(ErrorText.noSHA2RSA)) {
            _ = try await self.run(sshd, credential)
        }
    }

    /// An RSA key on both sides: RSA host key and RSA user key.
    func testRSAKeyOnAnRSAOnlyHost() async throws {
        let sshd = try ScratchSSHD.start(hostKeyType: "rsa")
        defer { sshd.stop() }
        let result = try await run(sshd, try authorizedKey(sshd, bits: 4096))
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "rsa-ok\n")
    }

    /// The wrong RSA key is a rejected key, as with any other key type.
    func testUnauthorizedRSAKeyIsRejected() async throws {
        let sshd = try ScratchSSHD.start()
        defer { sshd.stop() }
        let stranger = try Tools.generateKey(type: "rsa", bits: 2048)
        await assertThrows(.authFailed("Permission denied: the server rejected the key for \(sshd.user) (is it in authorized_keys?).")) {
            _ = try await self.run(sshd, .privateKey(openSSH: stranger.privateKey, passphrase: nil))
        }
    }
}
