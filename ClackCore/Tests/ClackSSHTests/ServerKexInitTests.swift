import Foundation
import XCTest
@testable import ClackSSH

/// Reading the server's KEXINIT off the wire, for a precise "no algorithms in common" error.
final class ServerKexInitTests: XCTestCase {
    private func kexInitStream(kex: String, hostKeys: String, ciphers: String, banner: String = "") -> [UInt8] {
        func nameList(_ s: String) -> [UInt8] {
            let b = Array(s.utf8)
            return [UInt8(b.count >> 24 & 0xFF), UInt8(b.count >> 16 & 0xFF), UInt8(b.count >> 8 & 0xFF), UInt8(b.count & 0xFF)] + b
        }
        var payload: [UInt8] = [20] + [UInt8](repeating: 0xAB, count: 16)
        payload += nameList(kex) + nameList(hostKeys) + nameList(ciphers) + nameList(ciphers)
        payload += nameList("hmac-sha2-256") + nameList("hmac-sha2-256") + nameList("none") + nameList("none") + nameList("") + nameList("")
        payload += [0, 0, 0, 0, 0]
        let padding = 8 - (payload.count + 5) % 8 + 8
        let length = 1 + payload.count + padding
        var packet: [UInt8] = [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF), UInt8(padding)]
        packet += payload + [UInt8](repeating: 0, count: padding)
        return Array((banner + "SSH-2.0-OpenSSH_9.6\r\n").utf8) + packet
    }

    func testParsesListsAfterBannerLines() throws {
        let stream = kexInitStream(
            kex: "sntrup761x25519-sha512,curve25519-sha256", hostKeys: "rsa-sha2-512,rsa-sha2-256",
            ciphers: "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com", banner: "hello\r\nnot yet\n"
        )
        let parsed = try XCTUnwrap(ServerKexInit.parse(stream))
        XCTAssertEqual(parsed.keyExchange, ["sntrup761x25519-sha512", "curve25519-sha256"])
        XCTAssertEqual(parsed.hostKeys, ["rsa-sha2-512", "rsa-sha2-256"])
        XCTAssertEqual(parsed.ciphers, ["chacha20-poly1305@openssh.com", "aes256-gcm@openssh.com"])
        // Any strict prefix is "not yet", never a wrong answer.
        for cut in [10, 30, stream.count - 1] {
            XCTAssertNil(ServerKexInit.parse(Array(stream.prefix(cut))), "cut \(cut)")
        }
    }

    func testMismatchMessages() {
        // RSA host keys with SHA-2 signatures are supported now; only SHA-1 ssh-rsa is not.
        let rsaOnly = ServerKexInit(keyExchange: ["curve25519-sha256"], hostKeys: ["rsa-sha2-512", "rsa-sha2-256"], ciphers: ["aes256-gcm@openssh.com"])
        XCTAssertNil(rsaOnly.mismatchDescription)
        let sha1RSAOnly = ServerKexInit(keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-rsa"], ciphers: ["aes256-gcm@openssh.com"])
        XCTAssertEqual(sha1RSAOnly.mismatchDescription, "The server only offers ssh-rsa host keys; this client supports ed25519, ECDSA and RSA (rsa-sha2-512/256) host keys (not ssh-rsa, which signs with SHA-1).")
        let dssOnly = ServerKexInit(keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-dss"], ciphers: ["aes256-gcm@openssh.com"])
        XCTAssertEqual(dssOnly.mismatchDescription, "The server only offers ssh-dss host keys; this client supports ed25519, ECDSA and RSA (rsa-sha2-512/256) host keys.")
        let ciphers = ServerKexInit(keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-ed25519"], ciphers: ["aes256-ctr"])
        XCTAssertEqual(ciphers.mismatchDescription?.hasPrefix("The server offers no cipher this client supports (server: aes256-ctr;"), true)
        let fine = ServerKexInit(keyExchange: ["curve25519-sha256"], hostKeys: ["ssh-ed25519"], ciphers: ["aes128-gcm@openssh.com"])
        XCTAssertNil(fine.mismatchDescription)
    }
}
