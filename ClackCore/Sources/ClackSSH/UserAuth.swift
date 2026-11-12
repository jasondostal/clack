import Foundation
import NIOCore
import NIOSSH
import ClackTransport

/// Signs in with one credential, plus whatever the server asks along the way.
///
/// 1. The credential first: the password, or the key (signing with rsa-sha2-512/256 for
///    RSA, as the server's `server-sig-algs` allows).
/// 2. A server that takes no plain passwords but does keyboard-interactive (PAM) gets a
///    keyboard-interactive try instead, as does a key host whose server takes no keys.
/// 3. After a partial success (the key was right, the server wants more) the second step:
///    keyboard-interactive (a one-time code), or a password the responder is asked for.
///
/// Keyboard-interactive questions go to the `KeyboardInteractive.responder` of the connect
/// call. Without one, a password credential answers a lone no-echo prompt once with the
/// password. A rejected keyboard-interactive try is tried again (a fresh round of
/// questions) up to `maximumPromptAttempts` times while there is a responder to ask.
///
/// A rejected password, key, or final set of answers ends the sign-in with a message
/// naming what was rejected; it never retries the same secret on its own (OpenSSH 9.8+
/// penalises repeated failures from one source). Event-loop confined, apart from the
/// responder, which runs in a Task.
final class UserAuthDelegate: NIOSSHClientInteractiveUserAuthenticationDelegate, @unchecked Sendable {
    enum Primary {
        case password(String)
        case key(NIOSSHPrivateKey)
    }

    private enum Method { case password, publicKey, keyboardInteractive, promptedPassword }

    static let maximumPromptAttempts = 3

    private let username: String
    private let primary: Primary
    private let responder: KeyboardInteractiveResponder?
    private let onAttempt: (@Sendable () -> Void)?
    private let handshake: HandshakeState?
    /// What the responder threw (the user cancelled, say): the connect call rethrows it as is.
    let responderFailure = FirstError()

    private var last: Method?
    private var keyboardInteractiveAttempts = 0
    private var promptedPasswordAttempts = 0
    private var round = 0
    /// The password went to a keyboard-interactive prompt without a responder.
    private var answeredWithPassword = false
    private var pendingQuestion: Task<Void, Never>?

    init(username: String, primary: Primary, responder: KeyboardInteractiveResponder?,
         onAttempt: (@Sendable () -> Void)?, handshake: HandshakeState?) {
        self.username = username
        self.primary = primary
        self.responder = responder
        self.onAttempt = onAttempt
        self.handshake = handshake
    }

    /// Stops waiting for an answer (the connection is gone).
    func cancelPendingQuestion() {
        pendingQuestion?.cancel()
    }

    // MARK: Offers

    func nextAuthenticationType(
        availableMethods methods: NIOSSHAvailableUserAuthenticationMethods,
        partialSuccess: Bool,
        nextChallengePromise promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard let last else { return offerPrimary(methods, promise) }
        if partialSuccess { return offerSecondStep(methods, promise) }

        let accepted = Self.describe(methods)
        switch last {
        case .password:
            if methods.contains(.password) {
                fail(promise, "Permission denied: the server rejected the password for \(username).")
            } else if methods.contains(.keyboardInteractive) {
                offerKeyboardInteractive(promise)
            } else {
                fail(promise, Self.passwordRefused(methods))
            }
        case .publicKey:
            if methods.contains(.publicKey) {
                fail(promise, "Permission denied: the server rejected the key for \(username) (is it in authorized_keys?).")
            } else if methods.contains(.keyboardInteractive), responder != nil {
                offerKeyboardInteractive(promise)
            } else {
                fail(promise, "The server does not accept key authentication (it accepts: \(accepted)).")
            }
        case .keyboardInteractive:
            if methods.contains(.keyboardInteractive), responder != nil,
               keyboardInteractiveAttempts < Self.maximumPromptAttempts {
                offerKeyboardInteractive(promise)
            } else if answeredWithPassword {
                fail(promise, "Permission denied: the server rejected the password for \(username).")
            } else {
                fail(promise, "Permission denied: the server rejected the answers for \(username).")
            }
        case .promptedPassword:
            if methods.contains(.password), promptedPasswordAttempts < Self.maximumPromptAttempts {
                offerPromptedPassword(promise)
            } else {
                fail(promise, "Permission denied: the server rejected the password for \(username).")
            }
        }
    }

    private func offerPrimary(_ methods: NIOSSHAvailableUserAuthenticationMethods,
                              _ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        switch primary {
        case .password(let password):
            guard methods.contains(.password) else {
                return fail(promise, Self.passwordRefused(methods))
            }
            offer(.password, .password(.init(password: password)), promise)
        case .key(let key):
            guard methods.contains(.publicKey) else {
                return fail(promise, "The server does not accept publickey authentication (it accepts: \(Self.describe(methods))).")
            }
            offer(.publicKey, .privateKey(.init(privateKey: key)), promise)
        }
    }

    /// The credential was accepted; the server wants another method too.
    private func offerSecondStep(_ methods: NIOSSHAvailableUserAuthenticationMethods,
                                 _ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        keyboardInteractiveAttempts = 0
        promptedPasswordAttempts = 0
        let accepted = Self.describe(methods)
        if methods.contains(.keyboardInteractive), responder != nil || isPassword {
            offerKeyboardInteractive(promise)
        } else if methods.contains(.password), responder != nil, !isPassword {
            offerPromptedPassword(promise)
        } else if methods.contains(.publicKey), isPassword {
            fail(promise, "The server accepted the password but also wants a key for \(username) (it accepts: \(accepted)). Sign in to this host with a key.")
        } else {
            fail(promise, "The server accepted the first sign-in step but wants another this connection can't do (it accepts: \(accepted)).")
        }
    }

    private func offerKeyboardInteractive(_ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        keyboardInteractiveAttempts += 1
        round = 0
        offer(.keyboardInteractive, .keyboardInteractive(.init()), promise)
    }

    /// A password the server needs as its second step (publickey then password): asked of
    /// the responder as a single no-echo prompt, then sent with the password method.
    private func offerPromptedPassword(_ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard let responder else { return fail(promise, "The server also wants a password for \(username).") }
        promptedPasswordAttempts += 1
        let challenge = KeyboardInteractiveChallenge(
            name: "", instruction: "", prompts: [KeyboardInteractivePrompt(text: "Password:", echo: false)],
            attempt: promptedPasswordAttempts, round: 1, isPasswordMethod: true)
        ask(responder, challenge, failing: promise) { [self] answers in
            offer(.promptedPassword, .password(.init(password: answers.first ?? "")), promise)
        }
    }

    private func offer(_ method: Method, _ offer: NIOSSHUserAuthenticationOffer.Offer,
                       _ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        last = method
        onAttempt?()
        promise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "ssh-connection", offer: offer))
    }

    private func fail<T>(_ promise: EventLoopPromise<T>, _ message: String) {
        promise.fail(TransportError.authFailed(message))
    }

    private var isPassword: Bool {
        if case .password = primary { return true }
        return false
    }

    // MARK: Keyboard-interactive questions

    func answerKeyboardInteractiveChallenge(
        _ challenge: NIOSSHKeyboardInteractiveChallenge,
        responsePromise promise: EventLoopPromise<[String]>
    ) {
        round += 1
        // A round without questions (PAM often ends with one) only wants an empty answer.
        guard !challenge.prompts.isEmpty else { return promise.succeed([]) }
        let question = KeyboardInteractiveChallenge(
            name: challenge.name, instruction: challenge.instruction,
            prompts: challenge.prompts.map { KeyboardInteractivePrompt(text: $0.prompt, echo: $0.echo) },
            attempt: keyboardInteractiveAttempts, round: round)
        if let responder {
            return ask(responder, question, failing: promise) { promise.succeed($0) }
        }
        if case .password(let password) = primary, question.isSinglePasswordPrompt, !answeredWithPassword {
            answeredWithPassword = true
            return promise.succeed([password])
        }
        let asked = question.prompts.map { "\u{201C}" + $0.text.trimmingCharacters(in: .whitespaces) + "\u{201D}" }
        fail(promise, "The server asks \(asked.joined(separator: ", ")) to sign in \(username), and there is no way to answer here.")
    }

    /// Asks the responder off the event loop, with the handshake watchdog paused while a
    /// person answers. A thrown error fails the sign-in with that error.
    private func ask<T>(_ responder: @escaping KeyboardInteractiveResponder, _ question: KeyboardInteractiveChallenge,
                        failing promise: EventLoopPromise<T>, then: @escaping ([String]) -> Void) {
        handshake?.pauseTimeout()
        let loop = promise.futureResult.eventLoop
        let failure = responderFailure
        let handshake = self.handshake
        let expected = question.prompts.count
        pendingQuestion = Task {
            do {
                let answers = try await responder(question)
                try Task.checkCancellation()
                loop.execute {
                    handshake?.armTimeout()
                    guard answers.count == expected else {
                        return promise.fail(TransportError.authFailed("\(answers.count) answers to \(expected) questions."))
                    }
                    then(answers)
                }
            } catch {
                failure.record(error)
                loop.execute {
                    handshake?.armTimeout()
                    promise.fail(error)
                }
            }
        }
    }

    /// A password host met a server that takes no passwords. When it takes keys, say
    /// what to do about it: this is what an imported or quick host runs into first.
    static func passwordRefused(_ methods: NIOSSHAvailableUserAuthenticationMethods) -> String {
        let base = "The server does not accept password authentication (it accepts: \(describe(methods)))."
        return methods.contains(.publicKey) ? base + " Choose a key for this host: edit it and set Sign in with to Key." : base
    }

    static func describe(_ methods: NIOSSHAvailableUserAuthenticationMethods) -> String {
        var names: [String] = []
        if methods.contains(.publicKey) { names.append("publickey") }
        if methods.contains(.password) { names.append("password") }
        if methods.contains(.keyboardInteractive) { names.append("keyboard-interactive") }
        if methods.contains(.hostBased) { names.append("hostbased") }
        return names.isEmpty ? "no method this client supports" : names.joined(separator: ", ")
    }
}
