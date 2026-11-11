import Crypto
import _CryptoExtras
import Foundation
import ClackTransport
import NIOSSH
import XCTest
@testable import ClackSSH

/// Keyboard-interactive sign-in (RFC 4256) and RSA host keys, end to end against
/// `InProcessSSHServer`. A real PAM stack is NOT exercised here (a non-root sshd can't run
/// one); the scripted server plays its part: one "Password:" prompt, several prompts, several
/// rounds, wrong answers, and a key followed by a one-time code.
final class KeyboardInteractiveTests: XCTestCase {
    private var server: InProcessSSHServer!

    override func tearDown() async throws {
        await server?.stop()
    }

    private func start(_ policy: InProcessSSHServer.AuthPolicy, authorizedKey: NIOSSHPublicKey? = nil,
                       hostKey: NIOSSHPrivateKey? = nil) async throws {
        server = try await InProcessSSHServer.start(authorizedKey: authorizedKey, hostKey: hostKey, policy: policy)
    }

    private var profile: HostProfile {
        HostProfile(name: "local", hostname: "127.0.0.1", port: server.port, username: server.username, auth: .password)
    }

    /// Runs `split` (exit 3) with `credential`, answering questions with `responder` if given.
    private func run(_ credential: Credential, responder: KeyboardInteractiveResponder? = nil,
                     hooks: ConnectHooks = ConnectHooks()) async throws -> SSHCommandResult {
        let profile = self.profile
        return try await withTimeout(20, "sign in") {
            try await KeyboardInteractive.$responder.withValue(responder) {
                try await SSHCommand.run(host: profile, credential: credential, knownHostKey: nil,
                                         validateHostKey: acceptAnyHostKey(), command: "split", stdin: nil,
                                         timeout: 10, options: SSHOptions(environment: [:]), hooks: hooks)
            }
        }
    }

    /// Records every challenge and answers from a script.
    final class Answerer: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [KeyboardInteractiveChallenge] = []
        private let answer: (KeyboardInteractiveChallenge) throws -> [String]

        init(_ answer: @escaping (KeyboardInteractiveChallenge) throws -> [String]) { self.answer = answer }

        var challenges: [KeyboardInteractiveChallenge] { lock.withLock { asked } }

        var responder: KeyboardInteractiveResponder {
            { [self] challenge in
                lock.withLock { asked.append(challenge) }
                return try answer(challenge)
            }
        }
    }

    struct UserCancelled: Error, Equatable {}

    // MARK: Password through keyboard-interactive

    /// PAM's usual "Password:" on a server that takes no plain passwords: the password
    /// credential answers it by itself (no responder needed), after the password method is refused.
    func testPasswordAnswersALonePAMPrompt() async throws {
        try await start(.pamPassword("correct horse"))
        let attempts = Counter()
        var hooks = ConnectHooks()
        hooks.onAuthAttempt = { attempts.increment() }
        let result = try await run(.password("correct horse"), hooks: hooks)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(server.exchange.methods, ["password", "keyboard-interactive"])
        XCTAssertEqual(server.exchange.questions, [["Password: "]])
        XCTAssertEqual(server.exchange.answers, [["correct horse"]])
        XCTAssertEqual(attempts.count, 2)
    }

    /// A wrong saved password through PAM reads like any wrong password, so the app asks again.
    func testWrongPasswordThroughPAMIsARejectedPassword() async throws {
        try await start(.pamPassword("correct horse"))
        await assertThrows(.authFailed("Permission denied: the server rejected the password for tester.")) {
            _ = try await self.run(.password("wrong"))
        }
        XCTAssertEqual(server.exchange.answers, [["wrong"]], "tried once, never again on its own")
    }

    /// With a responder, the responder answers (the app decides about saved passwords).
    func testResponderSeesThePromptWithItsEchoFlag() async throws {
        try await start(.pamPassword("correct horse"))
        let answerer = Answerer { _ in ["correct horse"] }
        let result = try await run(.password("unused"), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(answerer.challenges, [KeyboardInteractiveChallenge(prompts: [.init(text: "Password: ", echo: false)], attempt: 1, round: 1)])
        XCTAssertTrue(answerer.challenges[0].isSinglePasswordPrompt)
    }

    // MARK: Prompts and rounds

    func testSeveralPromptsInOneRound() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.keyboardInteractive])
        policy.rounds = [.init(name: "Example PAM", instruction: "Answer both questions.",
                               prompts: [("Password: ", false), ("Favourite colour: ", true)], answers: ["pw", "teal"])]
        try await start(policy)
        let answerer = Answerer { challenge in
            XCTAssertEqual(challenge.name, "Example PAM")
            XCTAssertEqual(challenge.instruction, "Answer both questions.")
            XCTAssertEqual(challenge.prompts.map(\.echo), [false, true])
            XCTAssertFalse(challenge.isSinglePasswordPrompt)
            return ["pw", "teal"]
        }
        let result = try await run(.password("unused"), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(answerer.challenges.count, 1)
        XCTAssertEqual(server.exchange.answers, [["pw", "teal"]])
    }

    /// Password, then a one-time code, then an empty round (answered without asking anyone).
    func testSeveralRounds() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.keyboardInteractive])
        policy.rounds = [
            .init(prompts: [("Password: ", false)], answers: ["pw"]),
            .init(instruction: "A code was sent to your phone.", prompts: [("Verification code: ", false)], answers: ["123456"]),
            .init(instruction: "Welcome.", prompts: [], answers: []),
        ]
        try await start(policy)
        let answerer = Answerer { $0.round == 1 ? ["pw"] : ["123456"] }
        let result = try await run(.password("unused"), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(answerer.challenges.map(\.round), [1, 2])
        XCTAssertEqual(answerer.challenges.map(\.attempt), [1, 1])
        XCTAssertEqual(answerer.challenges[1].instruction, "A code was sent to your phone.")
        XCTAssertEqual(server.exchange.answers, [["pw"], ["123456"], []])
    }

    /// A rejected answer starts a new attempt (fresh questions), up to three, then gives up.
    func testWrongAnswerThenRetry() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.keyboardInteractive])
        policy.rounds = [.init(prompts: [("Code: ", true)], answers: ["right"])]
        try await start(policy)
        let answerer = Answerer { $0.attempt == 1 ? ["wrong"] : ["right"] }
        let result = try await run(.password("unused"), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(answerer.challenges.map(\.attempt), [1, 2])
        XCTAssertEqual(server.exchange.answers, [["wrong"], ["right"]])
    }

    func testRetriesStopAfterThreeAttempts() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.keyboardInteractive])
        policy.rounds = [.init(prompts: [("Code: ", true)], answers: ["right"])]
        try await start(policy)
        let answerer = Answerer { _ in ["wrong"] }
        await assertThrows(.authFailed("Permission denied: the server rejected the answers for tester.")) {
            _ = try await self.run(.password("unused"), responder: answerer.responder)
        }
        XCTAssertEqual(answerer.challenges.map(\.attempt), [1, 2, 3])
    }

    /// Cancelling a prompt ends the sign-in with the responder's own error, untouched.
    func testUserCancelIsPassedThrough() async throws {
        try await start(.pamPassword("correct horse"))
        let answerer = Answerer { _ in throw UserCancelled() }
        do {
            _ = try await run(.password("unused"), responder: answerer.responder)
            XCTFail("should not sign in")
        } catch let error as UserCancelled {
            XCTAssertEqual(error, UserCancelled())
        }
        XCTAssertEqual(server.exchange.answers, [], "nothing was sent")
    }

    /// A person may take longer than the handshake watchdog: it waits while they answer.
    func testHandshakeTimeoutWaitsForThePerson() async throws {
        try await start(.pamPassword("correct horse"))
        var hooks = ConnectHooks()
        hooks.handshakeTimeout = .milliseconds(500)
        let responder: KeyboardInteractiveResponder = { _ in
            try await Task.sleep(nanoseconds: 1_200_000_000)
            return ["correct horse"]
        }
        let result = try await run(.password("unused"), responder: responder, hooks: hooks)
        XCTAssertEqual(result.exitStatus, 3)
    }

    /// Without a responder, a question that isn't a lone password prompt fails clearly.
    func testUnanswerableQuestionFailsClearly() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.keyboardInteractive])
        policy.rounds = [.init(prompts: [("Verification code: ", true)], answers: ["1"])]
        try await start(policy)
        await assertThrows(.authFailed("The server asks \u{201C}Verification code:\u{201D} to sign in tester, and there is no way to answer here.")) {
            _ = try await self.run(.password("unused"))
        }
    }

    // MARK: Key, then keyboard-interactive (partial success)

    func testKeyThenOneTimeCode() async throws {
        let key = P256.Signing.PrivateKey()
        var policy = InProcessSSHServer.AuthPolicy(methods: [.publicKey])
        policy.keyThenKeyboardInteractive = true
        policy.rounds = [.init(prompts: [("One-time code: ", true)], answers: ["424242"])]
        try await start(policy, authorizedKey: NIOSSHPrivateKey(p256Key: key).publicKey)
        let answerer = Answerer { _ in ["424242"] }
        let result = try await run(.signingKey(SSHSigningKey(p256: key)), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(server.exchange.methods, ["publickey", "keyboard-interactive"])
        XCTAssertEqual(answerer.challenges.first?.prompts, [.init(text: "One-time code: ", echo: true)])

        // No responder: nothing can answer the code.
        await assertThrows(.authFailed("The server accepted the first sign-in step but wants another this connection can't do (it accepts: keyboard-interactive).")) {
            _ = try await self.run(.signingKey(SSHSigningKey(p256: key)))
        }
    }

    /// A wrong key is still a wrong key: no fallback to questions.
    func testRejectedKeyIsNotFollowedByQuestions() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.publicKey, .keyboardInteractive])
        policy.rounds = [.init(prompts: [("Password: ", false)], answers: ["x"])]
        try await start(policy, authorizedKey: NIOSSHPrivateKey(p256Key: .init()).publicKey)
        let answerer = Answerer { _ in ["x"] }
        await assertThrows(.authFailed("Permission denied: the server rejected the key for tester (is it in authorized_keys?).")) {
            _ = try await self.run(.signingKey(SSHSigningKey(p256: P256.Signing.PrivateKey())), responder: answerer.responder)
        }
        XCTAssertTrue(answerer.challenges.isEmpty)
    }

    /// AuthenticationMethods publickey,password: the password is asked of the responder.
    func testKeyThenPassword() async throws {
        let key = P256.Signing.PrivateKey()
        var policy = InProcessSSHServer.AuthPolicy(methods: [.publicKey])
        policy.keyThenPassword = true
        try await start(policy, authorizedKey: NIOSSHPrivateKey(p256Key: key).publicKey)
        let answerer = Answerer { $0.attempt == 1 ? ["nope"] : ["second"] }
        let result = try await run(.signingKey(SSHSigningKey(p256: key)), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(server.exchange.methods, ["publickey", "password", "password"])
        XCTAssertEqual(answerer.challenges.map(\.isPasswordMethod), [true, true])
        XCTAssertEqual(answerer.challenges.map(\.attempt), [1, 2])
    }

    /// Password, then a code: the password method passes halfway, keyboard-interactive finishes.
    func testPasswordThenCode() async throws {
        var policy = InProcessSSHServer.AuthPolicy(methods: [.password])
        policy.passwordThenKeyboardInteractive = true
        policy.rounds = [.init(prompts: [("Code: ", true)], answers: ["7"])]
        try await start(policy)
        let answerer = Answerer { _ in ["7"] }
        let result = try await run(.password("correct horse"), responder: answerer.responder)
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(server.exchange.methods, ["password", "keyboard-interactive"])
    }

    // MARK: The transport connect paths

    func testPTYSessionSignsInThroughPrompts() async throws {
        try await start(.pamPassword("correct horse"))
        let profile = self.profile
        let answerer = Answerer { _ in ["correct horse"] }
        let transport = try await withTimeout(20, "connect") {
            try await KeyboardInteractive.$responder.withValue(answerer.responder) {
                try await SSHTransport.connect(host: profile, credential: .password("x"), size: TerminalSize(cols: 80, rows: 24),
                                               knownHostKey: nil, validateHostKey: acceptAnyHostKey(),
                                               options: SSHOptions(keepaliveInterval: nil, environment: [:]))
            }
        }
        let log = EventLog.start(transport)
        try await log.waitForOutput(containing: "fake-shell$ ")
        await transport.close()
        XCTAssertEqual(answerer.challenges.count, 1)
    }

    // MARK: RSA host keys

    /// A server whose host key is RSA: rsa-sha2-512 is negotiated and its signature checked,
    /// and the key reaches the trust check as "ssh-rsa" with its SHA256 fingerprint.
    func testRSAHostKey() async throws {
        let rsa = try _RSA.Signing.PrivateKey(keySize: .bits3072)
        let hostKey = try NIOSSHPrivateKey(rsaKey: rsa)
        try await start(.default, hostKey: hostKey)
        let seen = Box<HostKey>()
        let profile = self.profile
        let result = try await withTimeout(20, "exec") {
            try await SSHCommand.run(host: profile, credential: .password("correct horse"), knownHostKey: nil,
                                     validateHostKey: { presented, _ in seen.append(presented); return true }, command: "split")
        }
        XCTAssertEqual(result.exitStatus, 3)
        XCTAssertEqual(seen.values.count, 1)
        XCTAssertEqual(seen.values.first?.algorithm, "ssh-rsa")
        let line = String(openSSHPublicKey: hostKey.publicKey)
        XCTAssertEqual(seen.values.first?.fingerprint, try Tools.keygenFingerprint(ofPublicKeyLine: line))
    }
}
