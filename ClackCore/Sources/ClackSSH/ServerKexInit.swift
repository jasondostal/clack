import Foundation
import NIOCore

/// The algorithm lists from the server's (cleartext) KEXINIT, read off the wire so a failed
/// negotiation can say what the server wanted. swift-nio-ssh only reports "no match".
struct ServerKexInit: Equatable {
    var keyExchange: [String]
    var hostKeys: [String]
    var ciphers: [String] // server to client

    /// What the vendored swift-nio-ssh 0.15 offers as a client.
    static let clientKeyExchange = ["curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521"]
    static let clientHostKeys = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                                 "rsa-sha2-512", "rsa-sha2-256"]
    static let clientCiphers = ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com"]

    /// A message naming the list with nothing in common, or nil if all overlap.
    var mismatchDescription: String? {
        func disjoint(_ server: [String], _ client: [String]) -> Bool { Set(server).isDisjoint(with: client) }
        if disjoint(hostKeys, Self.clientHostKeys) {
            let sha1RSAOnly = !hostKeys.isEmpty && hostKeys.allSatisfy { $0 == "ssh-rsa" }
            return "The server only offers \(hostKeys.joined(separator: ", ")) host keys; this client supports ed25519, ECDSA and RSA (rsa-sha2-512/256) host keys"
                + (sha1RSAOnly ? " (not ssh-rsa, which signs with SHA-1)." : ".")
        }
        if disjoint(keyExchange, Self.clientKeyExchange) {
            return "The server offers no key exchange this client supports (server: \(keyExchange.joined(separator: ", ")); client: \(Self.clientKeyExchange.joined(separator: ", ")))."
        }
        if disjoint(ciphers, Self.clientCiphers) {
            return "The server offers no cipher this client supports (server: \(ciphers.joined(separator: ", ")); client: \(Self.clientCiphers.joined(separator: ", ")))."
        }
        return nil
    }

    /// Parses the start of the server's byte stream: optional banner lines, the version
    /// line, then the first binary packet. Nil until enough bytes arrived, or if malformed.
    static func parse(_ bytes: [UInt8]) -> ServerKexInit? {
        var i = 0
        // Lines up to and including "SSH-..." (RFC 4253 §4.2 allows lines before it).
        while true {
            guard let newline = bytes[i...].firstIndex(of: 0x0A) else { return nil }
            let isVersion = bytes[i...].starts(with: Array("SSH-".utf8))
            i = newline + 1
            if isVersion { break }
            if i > 8192 { return nil }
        }
        func u32(_ at: Int) -> Int? {
            guard at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        guard let length = u32(i), length < 65536, i + 4 + length <= bytes.count, length > 1 + 1 + 16 else { return nil }
        var p = i + 5 // past length and padding-length byte
        guard bytes[p] == 20 else { return nil } // SSH_MSG_KEXINIT
        p += 1 + 16 // message id, cookie
        let end = i + 4 + length
        func nameList() -> [String]? {
            guard let n = u32(p), p + 4 + n <= end else { return nil }
            let text = String(decoding: bytes[(p + 4)..<(p + 4 + n)], as: UTF8.self)
            p += 4 + n
            return text.split(separator: ",").map(String.init)
        }
        guard
            let kex = nameList(),
            let hostKeys = nameList(),
            nameList() != nil, // ciphers client to server
            let ciphers = nameList()
        else { return nil }
        return ServerKexInit(keyExchange: kex, hostKeys: hostKeys, ciphers: ciphers)
    }
}

/// First handler on the TCP channel: notes every read for the keepalive, and keeps the
/// first few KB from the server until its KEXINIT has been parsed.
final class InboundActivityHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    private let keepalive: Keepalive
    private let kexInit: KexInitBox
    private var prefix: [UInt8] = []
    private var sniffing = true

    init(keepalive: Keepalive, kexInit: KexInitBox) {
        self.keepalive = keepalive
        self.kexInit = kexInit
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        keepalive.noteActivity()
        if sniffing {
            prefix += unwrapInboundIn(data).readableBytesView
            if let parsed = ServerKexInit.parse(prefix) {
                kexInit.set(parsed)
                sniffing = false
                prefix = []
            } else if prefix.count > 70_000 {
                sniffing = false
                prefix = []
            }
        }
        context.fireChannelRead(data)
    }
}

final class KexInitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerKexInit?
    func set(_ value: ServerKexInit) { lock.withLock { stored = value } }
    var value: ServerKexInit? { lock.withLock { stored } }
}
