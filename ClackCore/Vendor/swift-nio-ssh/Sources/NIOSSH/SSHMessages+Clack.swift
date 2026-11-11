//===----------------------------------------------------------------------===//
//
// CLACK PATCH (RSA, keyboard-interactive): this whole file is added by Clack; it is not
// part of upstream swift-nio-ssh. See PATCHES.md at the root of this vendored copy.
//
// SSH_MSG_EXT_INFO (RFC 8308 §2.3), for `server-sig-algs`, and the keyboard-interactive
// messages SSH_MSG_USERAUTH_INFO_REQUEST / _RESPONSE (RFC 4256 §3.2, §3.4).
//
// Licensed under Apache License v2.0, like the rest of this package.
//
//===----------------------------------------------------------------------===//

import NIOCore

extension SSHMessage {
    struct ExtInfoMessage: Equatable {
        // SSH_MSG_EXT_INFO
        static let id: UInt8 = 7

        struct Extension: Equatable {
            var name: String
            var value: ByteBuffer
        }

        var extensions: [Extension]

        /// The `server-sig-algs` extension's algorithm names, if the message has one.
        var serverSignatureAlgorithms: [Substring]? {
            guard let value = self.extensions.first(where: { $0.name == "server-sig-algs" })?.value else {
                return nil
            }
            return String(decoding: value.readableBytesView, as: UTF8.self).split(separator: ",")
        }
    }

    struct UserAuthInfoRequestMessage: Equatable {
        // SSH_MSG_USERAUTH_INFO_REQUEST (shares its number with SSH_MSG_USERAUTH_PK_OK)
        static let id: UInt8 = 60

        struct Prompt: Equatable {
            var prompt: String
            var echo: Bool
        }

        var name: String
        var instruction: String
        var languageTag: String
        var prompts: [Prompt]
    }

    struct UserAuthInfoResponseMessage: Equatable {
        // SSH_MSG_USERAUTH_INFO_RESPONSE
        static let id: UInt8 = 61

        var responses: [String]
    }
}

extension ByteBuffer {
    /// No sane server sends more; a bound so a hostile count can't make us loop for long.
    private static let maximumCount: UInt32 = 1024

    enum Message60Kind {
        case incomplete
        case publicKeyOK
        case infoRequest
    }

    /// Message number 60 is SSH_MSG_USERAUTH_PK_OK or SSH_MSG_USERAUTH_INFO_REQUEST, depending
    /// on the method in progress. This client never sends a public key query, so it only
    /// ever gets info requests; the bytes decide, so the parser stays role-free:
    /// - starts with a key algorithm this library knows: PK_OK;
    /// - exactly two strings and nothing more: PK_OK with an unknown key (which the PK_OK
    ///   reader refuses, as upstream did); an info request has at least four fields;
    /// - anything else: an info request.
    func kindOfMessage60() -> Message60Kind {
        var copy = self
        guard let name = copy.readSSHString() else { return .incomplete }
        if NIOSSHPublicKey.knownAlgorithms.contains(where: { $0.elementsEqual(name.readableBytesView) }) {
            return .publicKeyOK
        }
        if copy.readSSHString() != nil, copy.readableBytes == 0 {
            return .publicKeyOK
        }
        return .infoRequest
    }

    mutating func readExtInfoMessage() -> SSHMessage.ExtInfoMessage? {
        self.rewindReaderOnNil { `self` in
            guard let count = self.readInteger(as: UInt32.self), count <= Self.maximumCount else {
                return nil
            }
            var extensions: [SSHMessage.ExtInfoMessage.Extension] = []
            for _ in 0..<count {
                guard let name = self.readSSHStringAsString(), let value = self.readSSHString() else {
                    return nil
                }
                extensions.append(.init(name: name, value: value))
            }
            return SSHMessage.ExtInfoMessage(extensions: extensions)
        }
    }

    mutating func writeExtInfoMessage(_ message: SSHMessage.ExtInfoMessage) -> Int {
        var written = self.writeInteger(UInt32(message.extensions.count))
        for var item in message.extensions {
            written += self.writeSSHString(item.name.utf8)
            written += self.writeSSHString(&item.value)
        }
        return written
    }

    mutating func readUserAuthInfoRequestMessage() -> SSHMessage.UserAuthInfoRequestMessage? {
        self.rewindReaderOnNil { `self` in
            guard
                let name = self.readSSHStringAsString(),
                let instruction = self.readSSHStringAsString(),
                let languageTag = self.readSSHStringAsString(),
                let count = self.readInteger(as: UInt32.self), count <= Self.maximumCount
            else {
                return nil
            }
            var prompts: [SSHMessage.UserAuthInfoRequestMessage.Prompt] = []
            for _ in 0..<count {
                guard let prompt = self.readSSHStringAsString(), let echo = self.readSSHBoolean() else {
                    return nil
                }
                prompts.append(.init(prompt: prompt, echo: echo))
            }
            return SSHMessage.UserAuthInfoRequestMessage(
                name: name,
                instruction: instruction,
                languageTag: languageTag,
                prompts: prompts
            )
        }
    }

    mutating func writeUserAuthInfoRequestMessage(_ message: SSHMessage.UserAuthInfoRequestMessage) -> Int {
        var written = self.writeSSHString(message.name.utf8)
        written += self.writeSSHString(message.instruction.utf8)
        written += self.writeSSHString(message.languageTag.utf8)
        written += self.writeInteger(UInt32(message.prompts.count))
        for prompt in message.prompts {
            written += self.writeSSHString(prompt.prompt.utf8)
            written += self.writeSSHBoolean(prompt.echo)
        }
        return written
    }

    mutating func readUserAuthInfoResponseMessage() -> SSHMessage.UserAuthInfoResponseMessage? {
        self.rewindReaderOnNil { `self` in
            guard let count = self.readInteger(as: UInt32.self), count <= Self.maximumCount else {
                return nil
            }
            var responses: [String] = []
            for _ in 0..<count {
                guard let response = self.readSSHStringAsString() else {
                    return nil
                }
                responses.append(response)
            }
            return SSHMessage.UserAuthInfoResponseMessage(responses: responses)
        }
    }

    mutating func writeUserAuthInfoResponseMessage(_ message: SSHMessage.UserAuthInfoResponseMessage) -> Int {
        var written = self.writeInteger(UInt32(message.responses.count))
        for response in message.responses {
            written += self.writeSSHString(response.utf8)
        }
        return written
    }
}
