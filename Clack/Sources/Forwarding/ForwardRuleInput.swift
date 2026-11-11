import ClackTransport
import Foundation

/// The forward rule editor's checks, as plain functions (unit-tested).
enum ForwardRuleInput {
    /// Rules one host may have: more is a mistake, and each is a listening port.
    static let maxRules = 16

    enum Field: String, Hashable, CaseIterable {
        case localPort, destinationHost, destinationPort, label
    }

    /// The text fields of the editor.
    struct Draft: Equatable {
        var kind: PortForward.Kind = .local
        var localPort = ""
        var destinationHost = "localhost"
        var destinationPort = ""
        var label = ""

        init() {}

        init(_ rule: PortForward) {
            kind = rule.kind
            localPort = String(rule.localPort)
            destinationHost = rule.kind == .local ? rule.destinationHost : "localhost"
            destinationPort = rule.kind == .local ? String(rule.destinationPort) : ""
            label = rule.label ?? ""
        }
    }

    static func port(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII), let value = Int(trimmed), (1...65535).contains(value) else {
            return nil
        }
        return value
    }

    /// The destination as the server should get it: trimmed, brackets off an IPv6 literal.
    static func destination(_ text: String) -> String {
        var host = text.trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }

    /// Problems by field. `others` are the host's other rules (a local port can't be
    /// taken twice).
    static func problems(_ draft: Draft, others: [PortForward]) -> [Field: String] {
        var found: [Field: String] = [:]
        let local = draft.localPort.trimmingCharacters(in: .whitespaces)
        if local.isEmpty {
            found[.localPort] = "Enter a port on this device."
        } else if let value = port(local) {
            if others.contains(where: { $0.localPort == value }) {
                found[.localPort] = "Another forward already uses port \(value)."
            }
        } else {
            found[.localPort] = "A port is 1 to 65535."
        }
        if draft.kind == .local {
            let host = destination(draft.destinationHost)
            if host.isEmpty {
                found[.destinationHost] = "Enter the host to reach, as the server sees it (localhost is the server itself)."
            } else if host.contains(where: { $0.isWhitespace || $0 == "/" }) {
                found[.destinationHost] = "A host name or address, without spaces or slashes."
            }
            let remote = draft.destinationPort.trimmingCharacters(in: .whitespaces)
            if remote.isEmpty {
                found[.destinationPort] = "Enter the port to reach."
            } else if port(remote) == nil {
                found[.destinationPort] = "A port is 1 to 65535."
            }
        }
        if draft.label.count > 40 {
            found[.label] = "Keep the label under 40 characters."
        }
        return found
    }

    /// A note (not a problem) about the local port: low ports may be refused.
    static func localPortNote(_ draft: Draft) -> String? {
        guard let value = port(draft.localPort), value < 1024 else { return nil }
        return "Ports below 1024 may not be available to apps; if it fails, pick one above 1023."
    }

    /// The rule, if the draft has no problems. Keeps `id` when editing.
    static func rule(from draft: Draft, id: UUID = UUID(), others: [PortForward]) -> PortForward? {
        guard problems(draft, others: others).isEmpty, let local = port(draft.localPort) else { return nil }
        let label = draft.label.trimmingCharacters(in: .whitespaces)
        switch draft.kind {
        case .local:
            guard let remote = port(draft.destinationPort) else { return nil }
            return PortForward(id: id, kind: .local, localPort: local, destinationHost: destination(draft.destinationHost),
                               destinationPort: remote, label: label.isEmpty ? nil : label)
        case .dynamic:
            return PortForward(id: id, kind: .dynamic, localPort: local, label: label.isEmpty ? nil : label)
        }
    }
}
