import Foundation

/// One question a server asks during keyboard-interactive sign-in (RFC 4256): a PAM
/// "Password:", a one-time code, anything a server's login stack wants to know.
public struct KeyboardInteractivePrompt: Equatable, Sendable, Codable {
    /// The server's words, e.g. "Password: " or "Verification code: ".
    public var text: String
    /// Whether the answer may be shown while typed. False for passwords and codes: use a
    /// secure field.
    public var echo: Bool

    public init(text: String, echo: Bool) {
        self.text = text
        self.echo = echo
    }
}

/// The questions of one keyboard-interactive round. A server may ask several in one
/// round and run several rounds (a password, then a code).
public struct KeyboardInteractiveChallenge: Equatable, Sendable {
    /// A title from the server; often empty.
    public var name: String
    /// Text to show above the prompts; often empty.
    public var instruction: String
    /// Never empty: a round without questions is acknowledged without asking anyone.
    public var prompts: [KeyboardInteractivePrompt]
    /// 1 for the first keyboard-interactive try; 2 and up after the server rejected the
    /// answers of the previous try and the client asked again.
    public var attempt: Int
    /// Round within this attempt, from 1.
    public var round: Int
    /// Set for a question the server didn't send as keyboard-interactive: a password the
    /// server needs after a key (publickey then password). Answering sends a password.
    public var isPasswordMethod: Bool

    public init(name: String = "", instruction: String = "", prompts: [KeyboardInteractivePrompt],
                attempt: Int = 1, round: Int = 1, isPasswordMethod: Bool = false) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
        self.attempt = attempt
        self.round = round
        self.isPasswordMethod = isPasswordMethod
    }

    /// The common PAM case: exactly one question, typed blind (a password).
    public var isSinglePasswordPrompt: Bool {
        prompts.count == 1 && !prompts[0].echo
    }
}

/// Answers a challenge with one string per prompt, in order. Throwing (e.g. because the
/// user cancelled) ends the sign-in, and the connect call throws that same error.
public typealias KeyboardInteractiveResponder = @Sendable (KeyboardInteractiveChallenge) async throws -> [String]

/// Where a connect call finds its `KeyboardInteractiveResponder`. A task-local, so the
/// app can attach one to a sign-in without every transport's connect signature (SSH,
/// mosh's bootstrap, SFTP) growing a parameter:
///
///     try await KeyboardInteractive.$responder.withValue(answer) {
///         try await SSHTransport.connect(...)
///     }
///
/// Without one, a password credential still answers a lone no-echo prompt (PAM's
/// "Password:") once with the password; any other question fails the sign-in.
public enum KeyboardInteractive {
    @TaskLocal public static var responder: KeyboardInteractiveResponder?
}
