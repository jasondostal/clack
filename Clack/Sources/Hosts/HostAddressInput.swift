import Foundation
import Network

/// What the host editor's hostname field understands besides a bare hostname, and the
/// editor's field checks. Pure functions, for tests.
enum HostAddressInput {
    struct Split: Equatable {
        var username: String?
        var hostname: String
        var port: Int?
    }

    /// Picks apart `user@host`, `host:port`, `user@[v6]:port`, `ssh://user@host:port`
    /// and `ssh [-p port] user@host` typed or pasted into the hostname field. nil when
    /// the text is just a hostname (nothing to move to other fields).
    ///
    /// `includePort` false: only split at `@` (while typing, `host:` may be half a port).
    static func split(_ input: String, includePort: Bool = true) -> Split? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = QuickConnectAddress.normalized(raw)
        var port: Int?
        var changed = text != raw
        guard !text.hasPrefix("ssh ") else { return nil }

        var username: String?
        if let at = text.lastIndex(of: "@") {
            username = String(text[..<at])
            text = String(text[text.index(after: at)...])
            changed = true
        }

        if includePort || changed {
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                let after = text[text.index(after: close)...]
                let host = String(text[text.index(after: text.startIndex)..<close])
                if !after.isEmpty {
                    guard after.hasPrefix(":"), let value = Int(after.dropFirst()) else { return nil }
                    port = value
                }
                text = host
                changed = true
            } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
                let portText = text[text.index(after: colon)...]
                if let value = Int(portText) {
                    port = value
                    text = String(text[..<colon])
                    changed = true
                }
            }
        }
        guard changed else { return nil }
        return Split(username: username, hostname: text, port: port)
    }

    // MARK: Checks (nil = fine)

    static func hostnameProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the server's hostname or IP address." }
        if trimmed.contains(where: \.isWhitespace) { return "A hostname can't contain spaces." }
        if trimmed.contains(where: { "[]/@?#".contains($0) || $0.isNewline }) {
            return "Enter a hostname or IP address without a path."
        }
        if trimmed.contains(":"), IPv6Address(trimmed) == nil {
            return "Check the IPv6 address or enter a numeric port."
        }
        return nil
    }

    static func portProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let value = Int(trimmed), (1...65535).contains(value) else {
            return "Port must be a number from 1 to 65535."
        }
        return nil
    }

    static func usernameProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the user to log in as." }
        if trimmed.contains(where: \.isWhitespace) { return "A username can't contain spaces." }
        if trimmed.contains(":") { return "Enter the password separately." }
        return nil
    }

    static func port(_ text: String) -> Int? {
        portProblem(text) == nil ? Int(text.trimmingCharacters(in: .whitespaces)) : nil
    }
}
