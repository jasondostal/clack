//===----------------------------------------------------------------------===//
//
// CLACK PATCH (agent forwarding): this whole file is added by Clack; it tests the
// agent-forwarding part of Clack's patch (Agent+Clack.swift, PATCHES.md).
//
// Licensed under Apache License v2.0, like the rest of this package.
//
//===----------------------------------------------------------------------===//

import Crypto
import _CryptoExtras
import NIOCore
import NIOEmbedded
import XCTest

@testable import NIOSSH

final class AgentForwardingClackTests: XCTestCase {
    // MARK: Wire format, laid out by hand from OpenSSH's PROTOCOL §2.1

    private func string(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return uint32(UInt32(bytes.count)) + bytes
    }

    private func uint32(_ n: UInt32) -> [UInt8] {
        [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
    }

    private func bytes(_ message: SSHMessage) -> [UInt8] {
        var buffer = ByteBuffer()
        buffer.writeSSHMessage(message)
        return Array(buffer.readableBytesView)
    }

    private func assertReadsBack(_ message: SSHMessage, file: StaticString = #filePath, line: UInt = #line) throws {
        let wire = bytes(message)
        var buffer = ByteBuffer()
        // Every truncation is "not yet" (nil), never an error, and the whole is the message.
        for byte in wire.dropLast() {
            buffer.writeInteger(byte)
            XCTAssertNil(try buffer.readSSHMessage(), file: file, line: line)
        }
        buffer.writeInteger(wire.last!)
        XCTAssertEqual(try buffer.readSSHMessage(), message, file: file, line: line)
        XCTAssertEqual(buffer.readableBytes, 0, file: file, line: line)
    }

    /// byte SSH_MSG_CHANNEL_REQUEST, uint32 recipient, string "auth-agent-req@openssh.com",
    /// boolean want reply; nothing else.
    func testAgentForwardingRequestWireFormat() throws {
        for wantReply in [true, false] {
            let message = SSHMessage(SSHChannelRequestEvent.AgentForwardingRequest(wantReply: wantReply), recipientChannel: 7)
            XCTAssertEqual(bytes(message), [98] + uint32(7) + string("auth-agent-req@openssh.com") + [wantReply ? 1 : 0])
            try assertReadsBack(message)
        }
        // And the request read off the wire becomes the public event (what a server sees).
        var buffer = ByteBuffer(bytes: [98] + uint32(3) + string("auth-agent-req@openssh.com") + [1])
        guard case .channelRequest(let request) = try buffer.readSSHMessage() else { return XCTFail("not a channel request") }
        XCTAssertEqual(request.type, .agentForwarding)
        XCTAssertEqual(SSHChannelRequestEvent.fromMessage(request) as? SSHChannelRequestEvent.AgentForwardingRequest,
                       .init(wantReply: true))
    }

    /// byte SSH_MSG_CHANNEL_OPEN, string "auth-agent@openssh.com", uint32 sender channel,
    /// uint32 initial window, uint32 maximum packet; no type-specific data.
    func testAgentChannelOpenWireFormat() throws {
        let message = SSHMessage.channelOpen(
            .init(type: .agentForwarding, senderChannel: 2, initialWindowSize: 2_097_152, maximumPacketSize: 32_768)
        )
        XCTAssertEqual(bytes(message),
                       [90] + string("auth-agent@openssh.com") + uint32(2) + uint32(2_097_152) + uint32(32_768))
        try assertReadsBack(message)
        XCTAssertEqual(SSHChannelType(SSHMessage.ChannelOpenMessage(type: .agentForwarding, senderChannel: 0,
                                                                     initialWindowSize: 0, maximumPacketSize: 0)),
                       .agentForwarding)
        XCTAssertEqual(SSHMessage.ChannelOpenMessage.ChannelType(SSHChannelType.agentForwarding), .agentForwarding)
    }

    /// Other unknown channel types are still refused by the parser, as upstream does.
    func testOtherUnknownChannelTypesStillThrow() {
        var buffer = ByteBuffer(bytes: [90] + string("x11") + uint32(1) + uint32(1) + uint32(1))
        XCTAssertThrowsError(try buffer.readSSHMessage()) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .unknownPacketType)
        }
    }

    // MARK: End to end, in memory

    /// The whole flow: client asks on its session, the server sees the request and
    /// answers, then opens an auth-agent channel the client accepts as `.agentForwarding`,
    /// and bytes flow both ways on it.
    func testAgentForwardingRequestAndChannelEndToEnd() throws {
        var acceptedTypes: [SSHChannelType] = []
        var clientAgentChannels: [Channel] = []
        let serverRecorder = UserEventExpecter()
        let clientRecorder = UserEventExpecter()
        let pair = BackToBackEmbeddedChannel()
        let harness = TestHarness()
        var serverChannels: [Channel] = []
        let clientHandler = NIOSSHHandler(
            role: .client(.init(userAuthDelegate: harness.clientAuthDelegate,
                                serverAuthDelegate: harness.clientServerAuthDelegate)),
            allocator: pair.client.allocator
        ) { channel, type in
            acceptedTypes.append(type)
            clientAgentChannels.append(channel)
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(ReadRecorder())
            }
        }
        let serverHandler = NIOSSHHandler(
            role: .server(.init(hostKeys: harness.serverHostKeys, userAuthDelegate: harness.serverAuthDelegate)),
            allocator: pair.server.allocator
        ) { channel, _ in
            serverChannels.append(channel)
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(serverRecorder)
            }
        }
        try pair.client.pipeline.syncOperations.addHandler(clientHandler)
        try pair.server.pipeline.syncOperations.addHandler(serverHandler)
        defer { try? pair.finish() }
        try pair.activate()
        try pair.interactInMemory()

        // 1. The request, on the client's session channel.
        let session = try pair.createNewChannel()
        try session.pipeline.syncOperations.addHandler(clientRecorder)
        try pair.interactInMemory()
        XCTAssertEqual(serverChannels.count, 1)
        let sent = session.eventLoop.makePromise(of: Void.self)
        session.pipeline.syncOperations.triggerUserOutboundEvent(
            SSHChannelRequestEvent.AgentForwardingRequest(wantReply: true), promise: sent)
        try pair.interactInMemory()
        XCTAssertNoThrow(try sent.futureResult.wait())
        XCTAssertEqual(serverRecorder.userEvents.last as? SSHChannelRequestEvent.AgentForwardingRequest,
                       .init(wantReply: true))
        serverChannels[0].triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        try pair.interactInMemory()
        XCTAssertTrue(clientRecorder.userEvents.last is ChannelSuccessEvent)

        // 2. The server opens an agent channel; the client's initializer sees its type.
        let server = try XCTUnwrap(try pair.server.pipeline.syncOperations.handler(type: NIOSSHHandler.self))
        let opened = pair.server.eventLoop.makePromise(of: Channel.self)
        server.createChannel(opened, channelType: .agentForwarding) { channel, _ in
            channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(ReadRecorder()) }
        }
        try pair.interactInMemory()
        let serverAgent = try opened.futureResult.wait()
        XCTAssertEqual(acceptedTypes, [.agentForwarding])
        XCTAssertEqual(try clientAgentChannels.first?.getOption(SSHChildChannelOptions.sshChannelType).wait(), .agentForwarding)

        // 3. Bytes both ways (the agent protocol rides on plain channel data).
        serverAgent.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: [0, 0, 0, 1, 11]))),
                                  promise: nil)
        try pair.interactInMemory()
        let clientReads = try XCTUnwrap(try clientAgentChannels.first?.pipeline.syncOperations.handler(type: ReadRecorder.self))
        XCTAssertEqual(clientReads.bytes, [0, 0, 0, 1, 11])
        clientAgentChannels[0].writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: [0, 0, 0, 1, 5]))),
                                             promise: nil)
        try pair.interactInMemory()
        let serverReads = try XCTUnwrap(try serverAgent.pipeline.syncOperations.handler(type: ReadRecorder.self))
        XCTAssertEqual(serverReads.bytes, [0, 0, 0, 1, 5])
    }

    /// A client whose initializer refuses the channel answers with a channel open failure.
    func testClientCanRefuseAnAgentChannel() throws {
        let pair = BackToBackEmbeddedChannel()
        let harness = TestHarness()
        let clientHandler = NIOSSHHandler(
            role: .client(.init(userAuthDelegate: harness.clientAuthDelegate,
                                serverAuthDelegate: harness.clientServerAuthDelegate)),
            allocator: pair.client.allocator
        ) { channel, _ in
            channel.eventLoop.makeFailedFuture(ChannelError.operationUnsupported)
        }
        let serverHandler = NIOSSHHandler(
            role: .server(.init(hostKeys: harness.serverHostKeys, userAuthDelegate: harness.serverAuthDelegate)),
            allocator: pair.server.allocator
        ) { channel, _ in channel.eventLoop.makeSucceededVoidFuture() }
        try pair.client.pipeline.syncOperations.addHandler(clientHandler)
        try pair.server.pipeline.syncOperations.addHandler(serverHandler)
        defer { try? pair.finish() }
        try pair.activate()
        try pair.interactInMemory()
        let opened = pair.server.eventLoop.makePromise(of: Channel.self)
        try XCTUnwrap(try pair.server.pipeline.syncOperations.handler(type: NIOSSHHandler.self))
            .createChannel(opened, channelType: .agentForwarding, nil)
        try pair.interactInMemory()
        XCTAssertThrowsError(try opened.futureResult.wait())
    }

    // MARK: Agent signatures

    /// `agentSignature` signs the data itself and writes "string algorithm, string blob":
    /// it reads back as the key's own signature type and verifies against the data.
    func testAgentSignaturesVerify() throws {
        let data = ByteBuffer(bytes: Array("session id, then a user auth request".utf8))
        let rsa = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let keys: [(NIOSSHPrivateKey, String)] = [
            (NIOSSHPrivateKey(ed25519Key: .init()), "ssh-ed25519"),
            (NIOSSHPrivateKey(p256Key: .init()), "ecdsa-sha2-nistp256"),
            (NIOSSHPrivateKey(p384Key: .init()), "ecdsa-sha2-nistp384"),
            (NIOSSHPrivateKey(p521Key: .init()), "ecdsa-sha2-nistp521"),
            (try NIOSSHPrivateKey(rsaKey: rsa), "rsa-sha2-512"),
        ]
        for (key, algorithm) in keys {
            var wire = ByteBuffer(bytes: try key.agentSignature(for: data.readableBytesView))
            var peek = wire
            XCTAssertEqual(peek.readSSHStringAsString(), algorithm)
            let signature = try XCTUnwrap(try wire.readSSHSignature(), algorithm)
            XCTAssertEqual(wire.readableBytes, 0, algorithm)
            XCTAssertTrue(key.publicKey.isValidSignature(signature, for: data), algorithm)
            XCTAssertFalse(key.publicKey.isValidSignature(signature, for: ByteBuffer(bytes: [1, 2, 3])), algorithm)
            XCTAssertEqual(key.isRSAKey, algorithm.hasPrefix("rsa"))
        }
        var sha256 = ByteBuffer(bytes: try NIOSSHPrivateKey(rsaKey: rsa).agentSignature(for: data.readableBytesView,
                                                                                       rsaAlgorithm: .sha256))
        XCTAssertEqual(sha256.getSSHStringAsString(), "rsa-sha2-256")
        let signature = try XCTUnwrap(try sha256.readSSHSignature())
        XCTAssertTrue(try NIOSSHPrivateKey(rsaKey: rsa).publicKey.isValidSignature(signature, for: data))
    }
}

/// Collects the bytes read on a child channel.
private final class ReadRecorder: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    var bytes: [UInt8] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .byteBuffer(let buffer) = unwrapInboundIn(data).data { bytes += buffer.readableBytesView }
    }
}

extension ByteBuffer {
    fileprivate func getSSHStringAsString() -> String? {
        var copy = self
        return copy.readSSHStringAsString()
    }
}
