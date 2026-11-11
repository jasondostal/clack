import Foundation
import ClackSSH
import ClackTransport
import XCTest
@testable import ClackMosh

/// Mosh through a jump host: only the SSH bootstrap goes through it. Against two
/// throwaway sshds and a local mosh-server, so the UDP (to 127.0.0.1) is reachable and
/// the session works; then with every datagram dropped, the error says why mosh can't
/// work through a jump host when the UDP port isn't directly reachable.
final class MoshJumpTests: XCTestCase {
    private func requireMoshServer() throws {
        guard ["/opt/homebrew/bin/mosh-server", "/usr/local/bin/mosh-server", "/usr/bin/mosh-server"]
                .contains(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("needs a local mosh-server")
        }
    }

    private func jump(_ server: JumpFixture) async throws -> SSHJumpHost {
        let credential = try server.credential()
        let host = server.host("bastion")
        return try await withTimeout(30, "jump host") {
            try await SSHJumpHost.connect(host: host, credential: credential, knownHostKey: nil, validateHostKey: { _, _ in true })
        }
    }

    func testMoshBootstrapsThroughAJumpHost() async throws {
        try requireMoshServer()
        let jumpServer = try JumpFixture.start()
        defer { jumpServer.stop() }
        let target = try JumpFixture.start()
        defer { target.stop() }
        let jump = try await jump(jumpServer)

        var options = MoshTestServer.options(networkTimeout: 30)
        options.server.locale = "LANG=en_US.UTF-8"  // macOS has no C.UTF-8
        options.jumpHost = jump
        let chosen = options
        let profile = target.host("mosh-target", carrier: .mosh)
        let credential = try target.credential()
        let transport = try await withTimeout(45, "mosh through the jump host") {
            try await MoshTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                            knownHostKey: nil, validateHostKey: { _, _ in true }, options: chosen)
        }
        // No peer address through a jump host: UDP goes to the hostname itself.
        XCTAssertNil(transport.connectInfo.peerAddress)
        // The bootstrap's SSH connection is done: only the caller's hold keeps the jump host up.
        jump.release()
        try await withTimeout(10, "jump host closes after the bootstrap") { await jump.waitUntilClosed() }

        let screen = HeadlessScreen.attach(transport.events)
        try await transport.send(Data("echo mosh-jumped-$((40+2))\r".utf8))
        try await screen.waitForScreen(containing: "mosh-jumped-42", timeout: 20)
        try await transport.send(Data("exit\r".utf8))
        try await screen.waitForFinish(timeout: 20)
        await transport.close()
    }

    /// Bootstrap through the jump host works, UDP never answers: the error says that
    /// mosh's UDP doesn't go through the jump host, and suggests SSH.
    func testUnansweredUDPThroughAJumpHostSaysWhy() async throws {
        try requireMoshServer()
        let jumpServer = try JumpFixture.start()
        defer { jumpServer.stop() }
        let target = try JumpFixture.start()
        defer { target.stop() }
        let jump = try await jump(jumpServer)
        defer { jump.release() }

        let started = PIDBox()
        var options = MoshTestServer.options(networkTimeout: 30, onBootstrap: { started.set($0.serverPID) })
        options.server.locale = "LANG=en_US.UTF-8"
        options.jumpHost = jump
        options.udpResponseTimeout = 2
        options.linkFactory = { _, _, _ in BlackHoleLink() }
        let chosen = options
        let profile = target.host("mosh-target", carrier: .mosh)
        let credential = try target.credential()
        defer { if let pid = started.value { kill(pid_t(pid), SIGTERM) } }
        do {
            _ = try await withTimeout(45, "mosh through the jump host") {
                try await MoshTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                                knownHostKey: nil, validateHostKey: { _, _ in true }, options: chosen)
            }
            XCTFail("connected with every datagram dropped")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("reached through the jump host bastion"), message)
            XCTAssertTrue(message.contains("not through bastion"), message)
            XCTAssertTrue(message.contains("with SSH instead"), message)
        }
        XCTAssertNotNil(started.value, "the bootstrap itself worked")
    }
}

/// Sends nowhere, hears nothing.
private final class BlackHoleLink: DatagramLink {
    func send(_ datagram: Data, completion: (() -> Void)?) { completion?() }
    func cancel() {}
    var localPort: UInt16? { nil }
}

private final class PIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?
    func set(_ value: Int?) { lock.withLock { stored = value } }
    var value: Int? { lock.withLock { stored } }
}
