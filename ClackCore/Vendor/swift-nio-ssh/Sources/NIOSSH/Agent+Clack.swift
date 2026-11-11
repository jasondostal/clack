//===----------------------------------------------------------------------===//
//
// CLACK PATCH (agent forwarding): this whole file is added by Clack; it is not part of
// upstream swift-nio-ssh. See PATCHES.md at the root of this vendored copy.
//
// OpenSSH agent forwarding (OpenSSH's PROTOCOL, §2.1): the `auth-agent-req@openssh.com`
// channel request a client sends on its session channel, the `auth-agent@openssh.com`
// channels the server then opens (SSHChannelType.agentForwarding), and signing arbitrary
// data with a private key the way an SSH agent does (draft-miller-ssh-agent §4.5), for
// the agent that answers on those channels.
//
// Licensed under Apache License v2.0, like the rest of this package.
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
import NIOCore

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension SSHMessage {
    /// The channel type a server opens for each connection to the forwarded agent.
    static let agentForwardingChannelType = "auth-agent@openssh.com"

    /// The session channel request that asks the server to forward an agent.
    static let agentForwardingRequestType = "auth-agent-req@openssh.com"

    init(_ event: SSHChannelRequestEvent.AgentForwardingRequest, recipientChannel: UInt32) {
        self = .channelRequest(
            SSHMessage.ChannelRequestMessage(
                recipientChannel: recipientChannel,
                type: .agentForwarding,
                wantReply: event.wantReply
            )
        )
    }
}

extension SSHChannelRequestEvent {
    /// `auth-agent-req@openssh.com`: asks the server to forward an SSH agent on this
    /// session. The server then sets `SSH_AUTH_SOCK` in the session and opens an
    /// ``SSHChannelType/agentForwarding`` channel for every program that connects to it.
    /// The request carries no data. A server that refuses (OpenSSH's
    /// `AllowAgentForwarding no`) answers with a channel failure when `wantReply`.
    public struct AgentForwardingRequest: Hashable, Sendable {
        /// Whether a reply to this request is desired.
        public var wantReply: Bool

        public init(wantReply: Bool) {
            self.wantReply = wantReply
        }
    }
}

extension NIOSSHPrivateKey {
    /// The SHA-2 algorithm of an RSA signature made for an agent client (its
    /// `SSH_AGENT_RSA_SHA2_256` / `_512` flag). SHA-1 (`ssh-rsa`) is not offered.
    public enum AgentRSASignatureAlgorithm: Sendable {
        case sha256
        case sha512
    }

    /// Whether this is an RSA key (whose signatures need an `AgentRSASignatureAlgorithm`).
    public var isRSAKey: Bool {
        if case .rsa = self.backingKey { return true }
        return false
    }

    /// Signs `data` as an SSH agent does for `SSH_AGENTC_SIGN_REQUEST`: the data itself
    /// (hashed by the key's own algorithm: SHA-256 for P-256, SHA-512 for P-521, none for
    /// Ed25519; RSA with `rsaAlgorithm`, RFC 8332), and returns the signature in SSH wire
    /// format (`string algorithm, string signature blob`, RFC 4253 §6.6), as
    /// `SSH_AGENT_SIGN_RESPONSE` carries it. `rsaAlgorithm` is ignored for other keys.
    public func agentSignature<Bytes: DataProtocol>(
        for data: Bytes,
        rsaAlgorithm: AgentRSASignatureAlgorithm = .sha512
    ) throws -> [UInt8] {
        let signature: NIOSSHSignature
        switch self.backingKey {
        case .ed25519(let key):
            signature = NIOSSHSignature(backingSignature: .ed25519(.data(try key.signature(for: data))))
        case .ecdsaP256(let key):
            signature = NIOSSHSignature(backingSignature: .ecdsaP256(try key.signature(for: data)))
        case .ecdsaP384(let key):
            signature = NIOSSHSignature(backingSignature: .ecdsaP384(try key.signature(for: data)))
        case .ecdsaP521(let key):
            signature = NIOSSHSignature(backingSignature: .ecdsaP521(try key.signature(for: data)))
        #if canImport(Darwin)
        case .secureEnclaveP256(let key):
            signature = NIOSSHSignature(backingSignature: .ecdsaP256(try key.signature(for: data)))
        #endif
        case .rsa(let key):
            signature = try RSAKeys.sign(data, with: key, algorithm: rsaAlgorithm == .sha256 ? .sha256 : .sha512)
        }
        var buffer = ByteBufferAllocator().buffer(capacity: 128)
        buffer.writeSSHSignature(signature)
        return Array(buffer.readableBytesView)
    }
}
