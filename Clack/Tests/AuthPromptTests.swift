import ClackTransport
import Security
import XCTest
@testable import Clack

private func prompt(_ text: String, echo: Bool = false) -> KeyboardInteractivePrompt { .init(text: text, echo: echo) }

/// The server's own questions (keyboard-interactive) as the app answers them: the saved
/// password once for a lone "Password:", everything else through the prompt card.
@MainActor
final class SignInQuestionsTests: XCTestCase {
    private var asked: [CredentialRequest] = []
    private var answers: [CredentialAnswer?] = []

    private func questions(password: String? = "saved", isPasswordHost: Bool = true, canSave: Bool = true) -> SignInQuestions {
        SignInQuestions(password: password, account: "u@box.example.net", isPasswordHost: isPasswordHost, canSave: canSave) { [unowned self] request in
            asked.append(request)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }

    private func answer(_ responses: String..., save: Bool = false) -> CredentialAnswer {
        CredentialAnswer(secret: responses.first ?? "", save: save, responses: responses)
    }

    func testSavedPasswordAnswersALonePasswordPromptOnce() async throws {
        let q = questions()
        let first = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")]))
        XCTAssertEqual(first, ["saved"])
        XCTAssertTrue(asked.isEmpty, "nobody was asked")
        XCTAssertTrue(q.answeredWithPassword)

        // Turned down: the next try asks, and says why.
        answers = [answer("typed", save: true)]
        let second = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")], attempt: 2))
        XCTAssertEqual(second, ["typed"])
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked[0].failure, "The server didn't accept the saved password.")
        XCTAssertTrue(asked[0].canSave, "a password host's password can be saved")
        XCTAssertEqual(asked[0].kind, .questions(ServerQuestions(prompts: [prompt("Password: ")])))
        XCTAssertTrue(q.passwordRejected)
        XCTAssertEqual(q.typedPassword, CredentialAnswer(secret: "typed", save: true))
    }

    func testSeveralPromptsAreAskedTogetherWithTheirEchoFlags() async throws {
        let q = questions()
        answers = [answer("pw", "teal")]
        let challenge = KeyboardInteractiveChallenge(name: "Example PAM", instruction: "Answer both.",
                                                     prompts: [prompt("Password: "), prompt("Colour: ", echo: true)])
        let responses = try await q.respond(challenge)
        XCTAssertEqual(responses, ["pw", "teal"])
        guard case .questions(let shown)? = asked.first?.kind else { return XCTFail("not asked") }
        XCTAssertEqual(shown.name, "Example PAM")
        XCTAssertEqual(shown.instruction, "Answer both.")
        XCTAssertEqual(shown.prompts.map(\.echo), [false, true])
        XCTAssertFalse(asked[0].canSave, "two questions aren't a password")
        XCTAssertNil(asked[0].failure)
        XCTAssertFalse(q.answeredWithPassword, "the saved password doesn't answer a round of two")
        XCTAssertNil(q.typedPassword)
    }

    /// Password (saved), then a one-time code (asked), in two rounds of one try.
    func testRounds() async throws {
        let q = questions()
        answers = [answer("123456")]
        let password = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password:")], round: 1))
        let code = try await q.respond(KeyboardInteractiveChallenge(instruction: "Code sent.", prompts: [prompt("Verification code: ", echo: true)], round: 2))
        XCTAssertEqual(password, ["saved"])
        XCTAssertEqual(code, ["123456"])
        XCTAssertEqual(asked.count, 1)
        XCTAssertNil(asked[0].failure, "a later round of the same try isn't a retry")
        XCTAssertFalse(q.passwordRejected)
    }

    /// The code was wrong, not the password: the retry says "answers", not "saved password".
    func testRetryAfterALaterRoundFailedBlamesTheAnswers() async throws {
        let q = questions()
        answers = [answer("1"), answer("pw again"), answer("2")]
        _ = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password:")], attempt: 1, round: 1))
        _ = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Code: ", echo: true)], attempt: 1, round: 2))
        let again = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password:")], attempt: 2, round: 1))
        XCTAssertEqual(again, ["pw again"], "the saved password is used once only")
        XCTAssertEqual(asked[1].failure, "The server didn't accept the answers.")
        XCTAssertFalse(q.passwordRejected)
    }

    func testCancelThrowsPromptCancelled() async {
        let q = questions(password: nil)
        answers = [nil]
        do {
            _ = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")]))
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error as? CredentialError, .promptCancelled)
        }
    }

    func testEmptyRoundIsAnsweredWithoutAsking() async throws {
        let q = questions()
        let none = try await q.respond(KeyboardInteractiveChallenge(prompts: []))
        XCTAssertEqual(none, [])
        XCTAssertTrue(asked.isEmpty)
    }

    func testEchoedOrSecondStepPromptsAreNeverAnsweredWithThePassword() async throws {
        let q = questions()
        answers = [answer("u"), answer("second")]
        _ = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Username: ", echo: true)]))
        let second = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password:")], isPasswordMethod: true))
        XCTAssertEqual(second, ["second"])
        XCTAssertEqual(asked.count, 2)
        guard case .questions(let shown)? = asked.last?.kind else { return XCTFail("not asked") }
        XCTAssertTrue(shown.isPasswordMethod)
    }

    /// A key host has no password: its lone "Password:" is asked, and is not a host password.
    func testKeyHostIsAsked() async throws {
        let q = questions(password: nil, isPasswordHost: false)
        answers = [answer("pw", save: true)]
        _ = try await q.respond(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")]))
        XCTAssertFalse(asked[0].canSave)
        XCTAssertNil(q.typedPassword)
    }

    func testPromptLabels() {
        XCTAssertEqual(ServerQuestionsPromptView.label("Password: "), "Password")
        XCTAssertEqual(ServerQuestionsPromptView.label("Verification code:"), "Verification code")
        XCTAssertEqual(ServerQuestionsPromptView.label("(1) Push  (2) SMS"), "(1) Push  (2) SMS")
        XCTAssertEqual(ServerQuestionsPromptView.label(" : "), "Answer")
    }
}

/// The sign-in loop with a server that asks questions: what reaches the carrier, what
/// the user sees, what gets saved. The fake carriers play the server through the
/// connect call's `KeyboardInteractive.responder`, as ClackSSH does.
@MainActor
final class SignInQuestionsConnectorTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 24)

    private func connector(_ credentials: InMemoryCredentials, canSave: Bool = true,
                           connect: @escaping CarrierConnect, ask: @escaping HostConnector.AskSecret) -> HostConnector {
        HostConnector(credentials: credentials,
                      knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                      carriers: CarrierConnectors(ssh: connect, mosh: connect), canSaveSecrets: canSave,
                      askHostKey: { _ in true }, askSecret: ask)
    }

    /// PAM-style server, password saved: signs in without showing anything.
    func testSavedPasswordGoesToThePAMPrompt() async throws {
        let host = HostProfile(name: "pam", hostname: "pam.example.net", username: "u", auth: .password)
        let credentials = InMemoryCredentials(passwords: [host.id: "saved"])
        let heard = Box<[String]>()
        var shown = 0
        let hostConnector = connector(credentials, connect: { _, _, _, _, _ in
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            heard.set(try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")])))
            return ScriptedTransport()
        }, ask: { _ in shown += 1; return nil })
        _ = try await hostConnector.connect(host, size: size)
        XCTAssertEqual(heard.value, ["saved"])
        XCTAssertEqual(shown, 0)
    }

    /// The saved password is turned down at the PAM prompt: the card asks (offering to
    /// save), the new password works and replaces the saved one.
    func testWrongSavedPasswordIsAskedAgainAndTheNewOneSaved() async throws {
        let host = HostProfile(name: "pam", hostname: "pam.example.net", username: "u", auth: .password)
        let credentials = InMemoryCredentials(passwords: [host.id: "old"])
        var requests: [CredentialRequest] = []
        let hostConnector = connector(credentials, connect: { _, _, _, _, _ in
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            var attempt = 1
            while true {
                let answer = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")], attempt: attempt))
                if answer == ["new"] { return ScriptedTransport() }
                attempt += 1
            }
        }, ask: { request in
            requests.append(request)
            return CredentialAnswer(secret: "new", save: true, responses: ["new"])
        })
        _ = try await hostConnector.connect(host, size: size)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.failure, "The server didn't accept the saved password.")
        XCTAssertEqual(requests.first?.canSave, true)
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertEqual(saved, "new")
        XCTAssertEqual(hostConnector.typedSecret, "new", "kept for Reconnect and Files")
    }

    /// A password typed into the password card that the PAM prompt then turns down is not saved.
    func testRejectedTypedPasswordIsNotSaved() async throws {
        let host = HostProfile(name: "pam", hostname: "pam.example.net", username: "u", auth: .password)
        let credentials = InMemoryCredentials()
        var requests: [CredentialRequest] = []
        let hostConnector = connector(credentials, connect: { _, _, _, _, _ in
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            _ = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")], attempt: 1))
            // Wrong; a second try with a code instead (the server changed its mind).
            _ = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Code: ", echo: true)], attempt: 2))
            return ScriptedTransport()
        }, ask: { request in
            requests.append(request)
            if case .questions = request.kind { return CredentialAnswer(secret: "9", save: false, responses: ["9"]) }
            return CredentialAnswer(secret: "typo", save: true)
        })
        _ = try await hostConnector.connect(host, size: size)
        XCTAssertEqual(requests.map(\.kind), [.password, .questions(ServerQuestions(prompts: [prompt("Code: ", echo: true)]))])
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertNil(saved, "the password the server turned down is not saved")
        XCTAssertNil(hostConnector.typedSecret)
    }

    /// A key host whose server wants a one-time code after the key.
    func testKeyThenCode() async throws {
        let keyID = UUID()
        let host = HostProfile(name: "2fa", hostname: "2fa.example.net", username: "u", auth: .key(id: keyID))
        let credentials = InMemoryCredentials(keys: [keyID: StoredKeyMaterial(name: "k", openSSH: OpenSSHKeyInfoTests.fakeKey(cipher: "none"))])
        var requests: [CredentialRequest] = []
        let hostConnector = connector(credentials, connect: { _, credential, _, _, _ in
            guard case .privateKey = credential else { throw TransportError.authFailed("no key") }
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            let code = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("One-time code: ", echo: true)]))
            XCTAssertEqual(code, ["424242"])
            return ScriptedTransport()
        }, ask: { request in
            requests.append(request)
            return CredentialAnswer(secret: "424242", save: false, responses: ["424242"])
        })
        _ = try await hostConnector.connect(host, size: size)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.account, "u@2fa.example.net")
        XCTAssertEqual(requests.first?.canSave, false)
    }

    func testCancelEndsTheSignIn() async {
        let host = HostProfile(name: "pam", hostname: "pam.example.net", username: "u", auth: .password)
        let credentials = InMemoryCredentials(passwords: [host.id: "saved"])
        let hostConnector = connector(credentials, connect: { _, _, _, _, _ in
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            _ = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Code: ", echo: true)]))
            return ScriptedTransport()
        }, ask: { _ in nil })
        do {
            _ = try await hostConnector.connect(host, size: size)
            XCTFail("should not connect")
        } catch {
            XCTAssertEqual(error as? CredentialError, .promptCancelled)
        }
    }

    /// The prompter: a question card goes away when the sign-in waiting for it is cancelled.
    func testQuestionCardGoesWhenTheSignInIsCancelled() async throws {
        let prompter = CredentialPrompter()
        let request = CredentialRequest(kind: .questions(ServerQuestions(prompts: [prompt("Code: ", echo: true)])),
                                        account: "u@h", failure: nil, canSave: false)
        let waiting = Task { await prompter.ask(request) }
        try await waitUntil { prompter.request != nil }
        waiting.cancel()
        let answer = await waiting.value
        XCTAssertNil(answer)
        try await waitUntil { prompter.request == nil }
    }

    /// Files signs in through the same loop: the server's questions show on its own card.
    func testFilesGetTheQuestionsToo() async throws {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password)
        let credentials = InMemoryCredentials(passwords: [host.id: "saved"])
        let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let controller = FileBrowserController(target: .host(host), open: { _, _, _, _ in
            let responder = try XCTUnwrap(KeyboardInteractive.responder)
            let password = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Password: ")]))
            XCTAssertEqual(password, ["saved"])
            let code = try await responder(KeyboardInteractiveChallenge(prompts: [prompt("Code: ", echo: true)], round: 2))
            guard code == ["7"] else { throw TransportError.authFailed("wrong code") }
            return DemoFileSystem.sample()
        }, credentials: credentials, knownHosts: knownHosts)
        let starting = Task { await controller.model.start() }
        try await waitUntil { controller.credentialPrompter.request != nil }
        guard case .questions(let shown)? = controller.credentialPrompter.request?.kind else { return XCTFail("no question card") }
        XCTAssertEqual(shown.prompts, [prompt("Code: ", echo: true)])
        controller.credentialPrompter.answer(CredentialAnswer(secret: "7", save: false, responses: ["7"]))
        await starting.value
        XCTAssertEqual(controller.model.phase, .ready)
        await controller.close()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { stored = value } }
    var value: T? { lock.withLock { stored } }
}

/// RSA keys through the store: a PEM key (made now by Security.framework) is stored as
/// an OpenSSH key and listed as "RSA 2048"; short keys are refused.
final class RSAKeyStoreTests: XCTestCase {
    private var store: CredentialStore!

    override func setUp() {
        store = CredentialStore(servicePrefix: "dev.ducktyping.clack.rsatest." + UUID().uuidString.prefix(8), preferences: nil)
    }

    override func tearDown() {
        for item in (try? CredentialStore.items(service: store.keyService, synchronizable: false)) ?? [] {
            try? CredentialStore.delete(service: store.keyService, account: item.account, synchronizable: kCFBooleanFalse as Any)
        }
    }

    /// A fresh RSA key in PEM (PKCS#1) armour.
    private static func pemKey(bits: Int) throws -> String {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: bits]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let der = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw error!.takeRetainedValue() as Error
        }
        let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN RSA PRIVATE KEY-----\n\(body)\n-----END RSA PRIVATE KEY-----\n"
    }

    func testPEMKeyRoundTripsAsAnOpenSSHKey() async throws {
        let pem = try Self.pemKey(bits: 2048)
        XCTAssertTrue(CredentialStore.looksLikePrivateKey(pem))
        XCTAssertFalse(CredentialStore.looksLikeOpenSSHKey(pem))
        let info = try await store.importKey(name: "laptop rsa", openSSH: pem, passphrase: "ignored")
        XCTAssertEqual(info.keyType, "RSA 2048")
        let listed = try await store.listKeys()
        XCTAssertEqual(listed, [info])
        let material = try await store.keyMaterial(id: info.id)
        XCTAssertEqual(material?.openSSH.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"), true)
        XCTAssertNil(material?.passphrase, "a converted key is stored unencrypted, without a passphrase")
        XCTAssertFalse(OpenSSHKeyInfo.isEncrypted(material?.openSSH ?? ""))
        let line = try await store.publicKeyLine(id: info.id)
        XCTAssertEqual(line?.hasPrefix("ssh-rsa AAAAB3NzaC1yc2E"), true)
        XCTAssertEqual(line?.hasSuffix(" laptop rsa"), true)
    }

    func testShortRSAKeyIsRefused() async throws {
        let pem = try Self.pemKey(bits: 1024)
        do {
            _ = try await store.importKey(name: "old", openSSH: pem, passphrase: nil)
            XCTFail("should refuse")
        } catch let error as CredentialError {
            guard case .unusableKey(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("only 1024 bits"), message)
        }
        let listed = try await store.listKeys()
        XCTAssertEqual(listed, [])
    }

    func testOtherKeysAreLabelledToo() async throws {
        let made = try await store.generateEd25519Key(name: "phone")
        XCTAssertEqual(made.info.keyType, "Ed25519")
        let listed = try await store.listKeys()
        XCTAssertEqual(listed.first?.keyType, "Ed25519")
        // Text in the armour that doesn't read is still taken, unlabelled (as before).
        let odd = try await store.importKey(name: "odd", openSSH: "-----BEGIN OPENSSH PRIVATE KEY-----\nbm90IGEga2V5\n-----END OPENSSH PRIVATE KEY-----", passphrase: nil)
        XCTAssertNil(odd.keyType)
        XCTAssertThrowsError(try { throw CredentialError.notOpenSSHKey }())
        do {
            _ = try await store.importKey(name: "pub", openSSH: "ssh-rsa AAAA laptop", passphrase: nil)
            XCTFail("a public key isn't imported")
        } catch {
            XCTAssertEqual(error as? CredentialError, .notOpenSSHKey)
        }
    }
}
