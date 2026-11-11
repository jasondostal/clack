import Foundation
import ClackMosh
import ClackSSH
import ClackTransport

/// Opens a terminal over one carrier. Same shape as `SSHTransport.connect` and
/// `MoshTransport.connect`, so tests can swap in fakes.
typealias CarrierConnect = @Sendable (
    _ host: HostProfile, _ credential: Credential, _ size: TerminalSize,
    _ knownHostKey: HostKey?, _ validateHostKey: @escaping HostKeyValidator
) async throws -> any TerminalTransport

/// One connect function per carrier. The only place in the app that names the
/// SSH and mosh transport types.
struct CarrierConnectors: Sendable {
    var ssh: CarrierConnect
    var mosh: CarrierConnect

    func connect(for carrier: Carrier) -> CarrierConnect {
        switch carrier {
        case .ssh: return ssh
        case .mosh: return mosh
        }
    }

    static let live = CarrierConnectors(
        ssh: { host, credential, size, known, validate in
            try await SSHTransport.connect(host: host, credential: credential, size: size,
                                           knownHostKey: known, validateHostKey: validate,
                                           options: SessionLocale.sshOptions())
        },
        mosh: { host, credential, size, known, validate in
            // The session applies the current setting again once running; this only
            // makes the first moments match it.
            let options = MoshConnectOptions(predictionDisplay: PredictionDisplay(AppSettings.predictionMode()),
                                             simulatedOneWayDelay: LaunchOptions.moshDelay)
            return try await MoshTransport.connect(host: host, credential: credential, size: size,
                                                   knownHostKey: known, validateHostKey: validate, options: options)
        })
}

/// Where saved secrets come from. `CredentialStore` (the Keychain) in the app.
protocol CredentialSource: Sendable {
    func password(hostID: UUID) async throws -> String?
    func setPassword(_ password: String, hostID: UUID) async throws
    /// nil when the key is no longer stored.
    func keyMaterial(id: UUID) async throws -> StoredKeyMaterial?
    func setPassphrase(_ passphrase: String, keyID: UUID) async throws
    /// A device-bound (Secure Enclave) key ready to sign; nil when `id` isn't one. May
    /// ask for Face ID / Touch ID / the passcode first (`reason` is shown).
    func deviceSigningKey(id: UUID, reason: String) async throws -> (any SigningKey)?
}

extension CredentialSource {
    /// Sources without device-bound keys (test fakes).
    func deviceSigningKey(id: UUID, reason: String) async throws -> (any SigningKey)? { nil }
}

struct StoredKeyMaterial: Sendable, Equatable {
    var name: String
    var openSSH: String
    var passphrase: String?
}

/// Turns a host into a live transport: resolves the credential (asking the user for
/// a password or passphrase that isn't saved), picks the carrier, and wires
/// trust-on-first-use to the prompt UI.
///
/// A rejected password or passphrase asks again, showing why; it never retries on
/// its own (OpenSSH 9.8+ penalises repeated failures from one source).
///
/// Questions the server asks while signing in (keyboard-interactive: PAM's
/// "Password:", a one-time code after a key) go to the same prompt card, as
/// `.questions` requests, through `SignInQuestions`; the host's password answers a
/// lone "Password:" by itself once. Every kind of connection gets this (terminal,
/// mosh bootstrap, Files), since it rides on the connect call's task.
@MainActor
final class HostConnector {
    typealias AskHostKey = @MainActor @Sendable (HostKeyRequest) async -> Bool
    typealias AskSecret = @MainActor (CredentialRequest) async -> CredentialAnswer?

    let credentials: any CredentialSource
    let knownHosts: KnownHostsStore
    let carriers: CarrierConnectors
    /// False for a quick-connect host: there is no saved host to keep a secret for.
    let canSaveSecrets: Bool
    private let askHostKey: AskHostKey
    private let askSecret: AskSecret
    /// Debug only: accept never-seen keys without asking (never a CHANGED key).
    var autoTrustNewKeys = false
    /// Told as the attempt moves on (for the connecting card).
    var onStep: (@MainActor @Sendable (ConnectStep) -> Void)?

    /// A secret the user typed that worked, kept in memory so Reconnect doesn't ask
    /// again. Dropped with the session. Readable so a second connection to the same
    /// host from this session (Files) can be handed it, in memory only.
    private(set) var typedSecret: String?

    init(credentials: any CredentialSource = CredentialStore.shared,
         knownHosts: KnownHostsStore = .shared,
         carriers: CarrierConnectors = .live,
         canSaveSecrets: Bool,
         askHostKey: @escaping AskHostKey,
         askSecret: @escaping AskSecret) {
        self.credentials = credentials
        self.knownHosts = knownHosts
        self.carriers = carriers
        self.canSaveSecrets = canSaveSecrets
        self.askHostKey = askHostKey
        self.askSecret = askSecret
    }

    func forgetTypedSecret() {
        typedSecret = nil
    }

    /// Starts this connector with a secret another connector to the same host already
    /// signed in with (the terminal's, for Files), as if it had been typed here: used
    /// before the Keychain, dropped and asked for again if the server rejects it.
    /// Never saved.
    func reuseTypedSecret(_ secret: String?) {
        guard let secret, !secret.isEmpty else { return }
        typedSecret = secret
    }

    func connect(_ host: HostProfile, size: TerminalSize) async throws -> any TerminalTransport {
        let connect = carriers.connect(for: host.carrier)
        return try await signIn(host) { credential, known, validate in
            try await connect(host, credential, size, known, validate)
        }
    }

    /// The sign-in loop every kind of connection to `host` shares (the terminal, the
    /// file browser): resolve the credential, call `open` with it and the host key
    /// check (and a responder for the server's questions, as
    /// `KeyboardInteractive.responder`), and ask again after a rejected password or
    /// passphrase.
    func signIn<Connection>(
        _ host: HostProfile,
        open: (_ credential: Credential, _ knownHostKey: HostKey?, _ validateHostKey: @escaping HostKeyValidator) async throws -> Connection
    ) async throws -> Connection {
        var failure: String?
        while true {
            let attempt = try await resolve(host, failure: failure)
            let questions = SignInQuestions(
                password: host.auth == .password ? attempt.secret?.value : nil,
                account: HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username),
                isPasswordHost: host.auth == .password, canSave: canSaveSecrets, ask: askSecret)
            let responder: KeyboardInteractiveResponder = { challenge in try await questions.respond(challenge) }
            onStep?(.connecting)
            do {
                let known = knownHosts.key(hostname: host.hostname, port: host.port)
                let validator = hostKeyValidator(for: host)
                let connection = try await KeyboardInteractive.$responder.withValue(responder) {
                    try await open(attempt.credential, known, validator)
                }
                await keep(attempt, host: host, questions: questions)
                return connection
            } catch TransportError.authFailed(let reason)
                        where attempt.secret != nil && AuthFailure.isWrongSecret(reason, kind: attempt.secret!.kind) {
                typedSecret = nil
                failure = reason
                // Back round: resolve() now always asks the user.
            }
        }
    }

    // MARK: Credentials

    private struct Attempt {
        struct Secret {
            var kind: SecretKind
            var value: String
            /// Set when the user typed it just now.
            var answer: CredentialAnswer?
            var keyID: UUID?
        }
        var credential: Credential
        /// nil when there is nothing the user could retype (an unencrypted key).
        var secret: Secret?
    }

    /// `failure` non-nil = the previous secret was rejected: ask, don't reuse.
    private func resolve(_ host: HostProfile, failure: String?) async throws -> Attempt {
        let account = HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
        switch host.auth {
        case .password:
            if failure == nil {
                if let typedSecret {
                    return Attempt(credential: .password(typedSecret), secret: .init(kind: .password, value: typedSecret))
                }
                if let saved = try await credentials.password(hostID: host.id) {
                    return Attempt(credential: .password(saved), secret: .init(kind: .password, value: saved))
                }
            }
            let answer = try await ask(CredentialRequest(kind: .password, account: account, failure: failure,
                                                         canSave: canSaveSecrets))
            return Attempt(credential: .password(answer.secret),
                           secret: .init(kind: .password, value: answer.secret, answer: answer))

        case .key(let id):
            guard let material = try await credentials.keyMaterial(id: id) else {
                // A Secure Enclave key: nothing to type, the enclave signs (mosh's bootstrap SSH too).
                if let key = try await credentials.deviceSigningKey(id: id, reason: "Sign in to \(account)") {
                    return Attempt(credential: .signingKey(key), secret: nil)
                }
                throw CredentialError.missingKey
            }
            guard OpenSSHKeyInfo.isEncrypted(material.openSSH) else {
                return Attempt(credential: .privateKey(openSSH: material.openSSH, passphrase: nil), secret: nil)
            }
            if failure == nil, let known = typedSecret ?? material.passphrase {
                return Attempt(credential: .privateKey(openSSH: material.openSSH, passphrase: known),
                               secret: .init(kind: .passphrase, value: known, keyID: id))
            }
            let answer = try await ask(CredentialRequest(kind: .passphrase(keyName: material.name), account: account,
                                                         failure: failure, canSave: canSaveSecrets))
            return Attempt(credential: .privateKey(openSSH: material.openSSH, passphrase: answer.secret),
                           secret: .init(kind: .passphrase, value: answer.secret, answer: answer, keyID: id))
        }
    }

    private func ask(_ request: CredentialRequest) async throws -> CredentialAnswer {
        guard let answer = await askSecret(request) else { throw CredentialError.promptCancelled }
        return answer
    }

    /// After a successful login: remember a typed secret for this session, and save
    /// it to the Keychain if the user asked to. A password typed into the server's own
    /// "Password:" prompt counts as the host's password; one the server turned down
    /// there is neither kept nor saved.
    private func keep(_ attempt: Attempt, host: HostProfile, questions: SignInQuestions) async {
        if let typed = questions.typedPassword {
            typedSecret = typed.secret
            guard typed.save, canSaveSecrets else { return }
            do { try await credentials.setPassword(typed.secret, hostID: host.id) } catch {
                NSLog("Clack: could not save the secret to the Keychain: %@", "\(error)")
            }
            return
        }
        if questions.passwordRejected { return }
        guard let secret = attempt.secret, let answer = secret.answer else { return }
        typedSecret = answer.secret
        guard answer.save, canSaveSecrets else { return }
        do {
            switch secret.kind {
            case .password: try await credentials.setPassword(answer.secret, hostID: host.id)
            case .passphrase: if let keyID = secret.keyID { try await credentials.setPassphrase(answer.secret, keyID: keyID) }
            }
        } catch {
            NSLog("Clack: could not save the secret to the Keychain: %@", "\(error)")
        }
    }

    // MARK: Host keys

    private func hostKeyValidator(for host: HostProfile) -> HostKeyValidator {
        let endpoint = HostKeyTrust.endpoint(hostname: host.hostname, port: host.port)
        let knownHosts = self.knownHosts
        let askHostKey = self.askHostKey
        let autoTrustNewKeys = self.autoTrustNewKeys
        let onStep = self.onStep
        return { presented, known in
            await onStep?(.verifyingHostKey)
            let trusted = await HostKeyTrust.validate(
                presented: presented,
                known: known,
                endpoint: endpoint,
                ask: { request in
                    if autoTrustNewKeys && !request.isChange { return true }
                    return await askHostKey(request)
                },
                remember: { key in
                    do {
                        try knownHosts.trust(key, hostname: host.hostname, port: host.port)
                    } catch {
                        NSLog("Clack: could not save known host %@: %@", endpoint, "\(error)")
                    }
                })
            if trusted { await onStep?(.authenticating) }
            return trusted
        }
    }
}

/// Reads `TransportError.authFailed` reasons. The contract has one case for every
/// auth failure, so the wording is matched (see ClackSSH's UserAuthDelegate and
/// PrivateKeyParser). Only a wrong secret is worth asking the user again for;
/// "the server doesn't accept passwords" or "key not in authorized_keys" are not.
enum AuthFailure {
    static func isWrongSecret(_ reason: String, kind: SecretKind) -> Bool {
        switch kind {
        case .password: return reason.contains("rejected the password")
        case .passphrase: return reason.localizedCaseInsensitiveContains("passphrase")
        }
    }
}

enum SecretKind { case password, passphrase }
