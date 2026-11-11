import Crypto
import Foundation
import ClackTransport
import XCTest
@testable import ClackSSH

/// Agent forwarding against real OpenSSH: throwaway sshds from tools/test-sshd. The first
/// ("box") is where the session runs with forwarding on; the second ("onward") is a server
/// `ssh` in that session signs in to with a key that exists only in this test process,
/// through the forwarded agent. The onward `ssh` ignores every config and key of the
/// account (-F /dev/null, no identity files) and keeps its known hosts in the sshd's own
/// directory, so the only way in is the forwarded agent.
///
/// (OpenSSH 10 puts the forwarded socket under ~/.ssh/agent of the account running sshd,
/// and removes it when the session ends; nothing else outside the sshd's directory is used.)
final class AgentForwardingTests: XCTestCase {
    private func start(_ count: Int, extraConfig: [Int: String] = [:]) throws -> [ScratchSSHD] {
        var started: [ScratchSSHD] = []
        do {
            for index in 0..<count { started.append(try ScratchSSHD.start(extraConfig: extraConfig[index])) }
        } catch {
            started.forEach { $0.stop() }
            throw error
        }
        return started
    }

    /// Signs and records what happened; `allow` decides every signature.
    private final class Recorder: @unchecked Sendable {
        let events = Box<SSHAgentEvent>()
        let requests = Box<SSHAgentSignRequest>()
        let allow: Bool
        init(allow: Bool = true) { self.allow = allow }

        func forwarding(_ identities: [SSHAgentIdentity]) -> SSHAgentForwarding {
            SSHAgentForwarding(identities: identities, signTimeout: 20,
                               authorize: { [self] request in requests.append(request); return allow },
                               onEvent: { [self] event in events.append(event) })
        }

        var signed: [String] {
            events.values.compactMap { if case .signed(let comment, _) = $0 { return comment } else { return nil } }
        }
    }

    /// `ssh` from the box to `onward` with nothing but the forwarded agent to sign in with.
    private func onwardSSH(_ onward: ScratchSSHD, from box: ScratchSSHD, command: String = "echo onward-ok") -> String {
        let knownHosts = box.dir.appendingPathComponent("onward_known_hosts").path
        return [
            "ssh", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentityFile=\(box.dir.path)/no-such-key",
            "-o", "IdentitiesOnly=no", "-o", "PreferredAuthentications=publickey",
            "-o", "UserKnownHostsFile=\(knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "StrictHostKeyChecking=no", "-o", "LogLevel=ERROR", "-o", "ControlPath=none",
            "-p", "\(onward.port)", "\(onward.user)@127.0.0.1", "'\(command)'",
        ].joined(separator: " ")
    }

    private func exec(_ box: ScratchSSHD, _ command: String, agent: SSHAgentForwarding?,
                      timeout: TimeInterval = 30) async throws -> SSHCommandResult {
        let credential = try box.credential()
        let profile = box.profile()
        return try await withTimeout(timeout + 10, "exec on the box") {
            try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                     validateHostKey: acceptAnyHostKey(), command: command, timeout: timeout,
                                     options: SSHOptions(environment: [:]), agent: agent)
        }
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private static func rsaKey() throws -> SSHSigningKey {
        try SSHSigningKey(openSSH: try Tools.generateKey(type: "rsa", bits: 3072).privateKey, passphrase: nil)
    }

    // MARK: Listing

    /// `ssh-add -L` on the server prints exactly the offered keys, in order, as their
    /// public key lines; SSH_AUTH_SOCK is set and the session says forwarding is active.
    func testSSHAddListsTheOfferedKeys() async throws {
        let servers = try start(1)
        defer { servers.forEach { $0.stop() } }
        let ed = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
        let p256 = SSHSigningKey(p256: P256.Signing.PrivateKey())
        let rsa = try Self.rsaKey()
        let identities = [SSHAgentIdentity(key: ed, comment: "laptop key"),
                          SSHAgentIdentity(key: p256, comment: "phone enclave"),
                          SSHAgentIdentity(key: rsa, comment: "old rsa")]
        let recorder = Recorder()
        let result = try await exec(servers[0], "test -S \"$SSH_AUTH_SOCK\" && ssh-add -L",
                                    agent: recorder.forwarding(identities))
        XCTAssertEqual(result.exitStatus, 0, text(result.stderr))
        XCTAssertEqual(text(result.stdout).split(separator: "\n").map(String.init), identities.map(\.publicKeyLine))
        XCTAssertEqual(result.agentForwarding, .active)
        XCTAssertEqual(recorder.events.values.first, .started)
        XCTAssertTrue(recorder.events.values.contains(.listed(count: 3)))
        XCTAssertTrue(recorder.requests.values.isEmpty, "listing signs nothing")

        // `ssh-add -l` fingerprints match ours (ssh-keygen's format).
        let fingerprints = try await exec(servers[0], "ssh-add -l", agent: recorder.forwarding(identities))
        let printed = text(fingerprints.stdout).split(separator: "\n").map { $0.split(separator: " ")[1] }.map(String.init)
        XCTAssertEqual(printed, identities.map(\.fingerprint))
    }

    /// Forwarding off: no request, no socket.
    func testWithoutForwardingSSHAuthSockIsUnset() async throws {
        let servers = try start(1)
        defer { servers.forEach { $0.stop() } }
        let result = try await exec(servers[0], "printf '[%s]' \"$SSH_AUTH_SOCK\"", agent: nil)
        XCTAssertEqual(text(result.stdout), "[]")
        XCTAssertEqual(result.agentForwarding, .off)
    }

    /// Only the keys offered are there, whatever else the server would accept.
    func testOnlyTheSelectedKeysAreListedAndUsable() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (box, onward) = (servers[0], servers[1])
        let offered = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
        let notOffered = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
        try onward.authorize(notOffered.publicKeyLine(comment: "not offered"))
        let recorder = Recorder()
        let agent = recorder.forwarding([SSHAgentIdentity(key: offered, comment: "offered")])
        let listed = try await exec(box, "ssh-add -L", agent: agent)
        XCTAssertEqual(text(listed.stdout), offered.publicKeyLine(comment: "offered") + "\n")
        let result = try await exec(box, onwardSSH(onward, from: box), agent: agent)
        XCTAssertEqual(result.exitStatus, 255, "the onward server only knows the key that wasn't offered")
        XCTAssertTrue(recorder.signed.isEmpty)
    }

    // MARK: Onward logins

    private func assertOnwardLogin(_ key: SSHSigningKey, comment: String, load: (@Sendable () async throws -> SSHSigningKey)? = nil,
                                   file: StaticString = #filePath, line: UInt = #line) async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (box, onward) = (servers[0], servers[1])
        try onward.authorize(key.publicKeyLine(comment: comment))
        let identity = load.map { SSHAgentIdentity(publicKeyBlob: key.publicKeyBlob, comment: comment, load: $0) }
            ?? SSHAgentIdentity(key: key, comment: comment)
        let recorder = Recorder()
        let result = try await exec(box, onwardSSH(onward, from: box), agent: recorder.forwarding([identity]))
        XCTAssertEqual(text(result.stdout), "onward-ok\n", text(result.stderr), file: file, line: line)
        XCTAssertEqual(result.exitStatus, 0, file: file, line: line)
        XCTAssertEqual(recorder.signed, [comment], file: file, line: line)
        let request = try XCTUnwrap(recorder.requests.values.first, file: file, line: line)
        XCTAssertEqual(request.userAuthUser, onward.user, "the request names who it signs in as", file: file, line: line)
    }

    func testOnwardLoginWithEd25519() async throws {
        try await assertOnwardLogin(SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey()), comment: "ed25519 key")
    }

    func testOnwardLoginWithP256() async throws {
        try await assertOnwardLogin(SSHSigningKey(p256: P256.Signing.PrivateKey()), comment: "p256 key")
    }

    /// OpenSSH asks for rsa-sha2-512/256 (flags 4/2); a SHA-1 signature is never made.
    func testOnwardLoginWithRSA() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (box, onward) = (servers[0], servers[1])
        let key = try Self.rsaKey()
        try onward.authorize(key.publicKeyLine(comment: "rsa key"))
        let recorder = Recorder()
        let result = try await exec(box, onwardSSH(onward, from: box), agent: recorder.forwarding([SSHAgentIdentity(key: key, comment: "rsa key")]))
        XCTAssertEqual(text(result.stdout), "onward-ok\n", text(result.stderr))
        let flags = try XCTUnwrap(recorder.requests.values.first?.flags)
        XCTAssertNotEqual(flags & (SSHAgentProtocol.rsaSHA256 | SSHAgentProtocol.rsaSHA512), 0, "asked for SHA-2")
    }

    /// The real Secure Enclave, when this Mac lets a test process make a key: the enclave
    /// signs the onward login, loaded per signature as the app does.
    func testOnwardLoginWithSecureEnclaveKey() async throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave here") }
        let enclaveKey: SecureEnclave.P256.Signing.PrivateKey
        do { enclaveKey = try SecureEnclave.P256.Signing.PrivateKey() } catch {
            throw XCTSkip("the Secure Enclave refused a key to this process: \(error)")
        }
        let blob = enclaveKey.dataRepresentation
        let loads = Counter()
        try await assertOnwardLogin(SSHSigningKey(secureEnclaveP256: enclaveKey), comment: "enclave key") {
            loads.increment()
            return SSHSigningKey(secureEnclaveP256: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob))
        }
        XCTAssertEqual(loads.count, 1)
    }

    /// Denied: the onward `ssh` gets SSH_AGENT_FAILURE and fails cleanly (exit 255,
    /// permission denied); the session that asked is fine and says what happened.
    func testDeniedSignatureFailsTheOnwardLoginCleanly() async throws {
        let servers = try start(2)
        defer { servers.forEach { $0.stop() } }
        let (box, onward) = (servers[0], servers[1])
        let key = SSHSigningKey(ed25519: Curve25519.Signing.PrivateKey())
        try onward.authorize(key.publicKeyLine(comment: "denied key"))
        let recorder = Recorder(allow: false)
        let result = try await exec(box, onwardSSH(onward, from: box) + "; echo after=$?",
                                    agent: recorder.forwarding([SSHAgentIdentity(key: key, comment: "denied key")]))
        XCTAssertEqual(text(result.stdout), "after=255\n", text(result.stderr))
        XCTAssertTrue(text(result.stderr).contains("Permission denied"), text(result.stderr))
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertTrue(recorder.events.values.contains(.refused(comment: "denied key", fingerprint: SSHAgentIdentity(key: key, comment: "").fingerprint,
                                                               reason: .denied)))
        XCTAssertTrue(recorder.signed.isEmpty)
    }

    // MARK: Terminal sessions

    /// A server that doesn't allow forwarding: the session still connects and works, the
    /// transport says why there is no agent, and there is no socket.
    func testServerThatRefusesForwardingStillConnects() async throws {
        let servers = try start(1, extraConfig: [0: "AllowAgentForwarding no"])
        defer { servers.forEach { $0.stop() } }
        let recorder = Recorder()
        let credential = try servers[0].credential()
        let profile = servers[0].profile()
        let agent = recorder.forwarding([SSHAgentIdentity(key: SSHSigningKey(ed25519: .init()), comment: "k")])
        let transport = try await withTimeout(30, "session") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 80, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:]), agent: agent)
        }
        XCTAssertEqual(transport.agentForwarding, .refused(SSHAgentForwardingStatus.refusedMessage))
        XCTAssertTrue(SSHAgentForwardingStatus.refusedMessage.contains("AllowAgentForwarding no"))
        XCTAssertEqual(recorder.events.values, [.refusedByServer(SSHAgentForwardingStatus.refusedMessage)])
        let log = EventLog.start(transport)
        try await transport.send(Data("printf 'sock[%s]-%s\\n' \"$SSH_AUTH_SOCK\" $((40+2))\r".utf8))
        try await log.waitForOutput(containing: "sock[]-42")
        await transport.close()
    }

    /// Through a jump host: the terminal session on the target forwards the agent (and
    /// only it: the jump host's connection never opens a session), and from the target
    /// `ssh` signs in to a third server with the phone's key.
    func testForwardingThroughAJumpHost() async throws {
        let servers = try start(3)
        defer { servers.forEach { $0.stop() } }
        let (bastion, target, onward) = (servers[0], servers[1], servers[2])
        let key = SSHSigningKey(p256: P256.Signing.PrivateKey())
        try onward.authorize(key.publicKeyLine(comment: "phone key"))
        let jumpCredential = try bastion.credential()
        let jumpHost = bastion.host("bastion")
        let jump = try await withTimeout(30, "jump host") {
            try await SSHJumpHost.connect(host: jumpHost, credential: jumpCredential, knownHostKey: nil,
                                          validateHostKey: acceptAnyHostKey(), options: SSHOptions(environment: [:]))
        }
        let recorder = Recorder()
        let agent = recorder.forwarding([SSHAgentIdentity(key: key, comment: "phone key")])
        let credential = try target.credential()
        let profile = target.host("web")
        let transport = try await withTimeout(30, "session through the jump host") {
            try await SSHTransport.connect(host: profile, credential: credential, size: TerminalSize(cols: 200, rows: 24),
                                           knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                           options: SSHOptions(environment: [:], jumpHost: jump), agent: agent)
        }
        jump.release()
        XCTAssertEqual(transport.agentForwarding, .active)
        let log = EventLog.start(transport)
        try await transport.send(Data((onwardSSH(onward, from: target, command: "echo onward-$((6*7))") + "\r").utf8))
        try await log.waitForOutput(containing: "onward-42", timeout: 30)
        XCTAssertEqual(recorder.signed, ["phone key"])
        await transport.close()
    }
}
