//===----------------------------------------------------------------------===//
//
// CLACK PATCH (keyboard-interactive): this whole file is added by Clack; it is not part
// of upstream swift-nio-ssh. See PATCHES.md at the root of this vendored copy.
//
// Keyboard-interactive user authentication (RFC 4256) for clients and servers, plus a
// partial-success aware client delegate.
//
// Licensed under Apache License v2.0, like the rest of this package.
//
//===----------------------------------------------------------------------===//

import NIOCore

/// The questions a server asks in one keyboard-interactive round (RFC 4256 §3.2).
public struct NIOSSHKeyboardInteractiveChallenge: Hashable, Sendable {
    public struct Prompt: Hashable, Sendable {
        /// The question, e.g. "Password: ".
        public var prompt: String
        /// Whether the answer may be shown as it is typed (false for passwords and codes).
        public var echo: Bool

        public init(prompt: String, echo: Bool) {
            self.prompt = prompt
            self.echo = echo
        }
    }

    /// Shown as a title; often empty.
    public var name: String
    /// Shown above the prompts; often empty.
    public var instruction: String
    /// May be empty: the server then only wants an (empty) acknowledgement.
    public var prompts: [Prompt]

    public init(name: String, instruction: String, prompts: [Prompt]) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
    }
}

extension NIOSSHUserAuthenticationOffer.Offer {
    /// A keyboard-interactive offer. The server's questions go to the delegate.
    public struct KeyboardInteractive: Sendable {
        /// Hints for the server (RFC 4256 §3.1); normally empty.
        public var submethods: String

        public init(submethods: String = "") {
            self.submethods = submethods
        }
    }
}

extension NIOSSHUserAuthenticationRequest.Request {
    /// A client's keyboard-interactive request, as a server sees it.
    public struct KeyboardInteractive: Hashable, Sendable {
        public var submethods: String

        public init(submethods: String) {
            self.submethods = submethods
        }
    }

    /// A client's answers to the previous ``NIOSSHKeyboardInteractiveChallenge``, in order.
    public struct KeyboardInteractiveResponse: Hashable, Sendable {
        public var responses: [String]

        public init(responses: [String]) {
            self.responses = responses
        }
    }
}

/// A client user auth delegate that can also do keyboard-interactive authentication, and
/// is told when the previous method partially succeeded.
///
/// When the delegate conforms, ``NIOSSH`` calls the `partialSuccess:` variant of
/// `nextAuthenticationType` instead of the plain one.
public protocol NIOSSHClientInteractiveUserAuthenticationDelegate: NIOSSHClientUserAuthenticationDelegate {
    /// As `nextAuthenticationType(availableMethods:nextChallengePromise:)`. `partialSuccess`
    /// is true when the server accepted the last offer but needs another method as well
    /// (RFC 4252 §5.1), e.g. a key and then a one-time code.
    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        partialSuccess: Bool,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    )

    /// The server asks `challenge` after a `.keyboardInteractive` offer. Succeed the promise
    /// with one answer per prompt, in order (an empty array for no prompts). Failing it ends
    /// the connection with that error.
    func answerKeyboardInteractiveChallenge(
        _ challenge: NIOSSHKeyboardInteractiveChallenge,
        responsePromise: EventLoopPromise<[String]>
    )
}

extension NIOSSHClientInteractiveUserAuthenticationDelegate {
    public func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        self.nextAuthenticationType(
            availableMethods: availableMethods,
            partialSuccess: false,
            nextChallengePromise: nextChallengePromise
        )
    }
}

extension NIOSSHKeyboardInteractiveChallenge {
    init(_ message: SSHMessage.UserAuthInfoRequestMessage) {
        self.init(
            name: message.name,
            instruction: message.instruction,
            prompts: message.prompts.map { Prompt(prompt: $0.prompt, echo: $0.echo) }
        )
    }
}

extension SSHMessage.UserAuthInfoRequestMessage {
    init(_ challenge: NIOSSHKeyboardInteractiveChallenge) {
        self.init(
            name: challenge.name,
            instruction: challenge.instruction,
            languageTag: "",
            prompts: challenge.prompts.map { Prompt(prompt: $0.prompt, echo: $0.echo) }
        )
    }
}
