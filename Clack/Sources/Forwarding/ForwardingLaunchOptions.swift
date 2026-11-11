#if DEBUG
import ClackTransport
import SwiftUI

/// Debug launch arguments for jump hosts and port forwards (screenshots; see
/// LaunchOptions.swift for the rest):
///
///     -debugForwards <name>       hosts list: open that host's port forwards panel
///     -debugForwardsDemo YES      the panel shows a made-up live session (listening,
///                                 a failed rule, connection counts) instead of a real one
///     -debugEditorScroll route|forwards
///                                 host editor: scroll to Connect through, or Port forwards
///     -debugJumpPrompt hostkey|password
///                                 hosts list: the host key or password card as a jump
///                                 host's sign-in shows it (sample host, no server)
extension LaunchOptions {
    static var forwardsPanel: String? { UserDefaults.standard.string(forKey: "debugForwards") }
    static var forwardsDemo: Bool { UserDefaults.standard.bool(forKey: "debugForwardsDemo") }
    static var editorScroll: String? { UserDefaults.standard.string(forKey: "debugEditorScroll") }
    static var jumpPrompt: String? { UserDefaults.standard.string(forKey: "debugJumpPrompt") }
}

/// A made-up live session for the forwards panel.
enum ForwardsDemo {
    private final class Source: ForwardStateSource, @unchecked Sendable {
        let rows: [ForwardRowState]
        private var open: [AsyncStream<[ForwardRowState]>.Continuation] = []
        init(rows: [ForwardRowState]) { self.rows = rows }
        func rowUpdates() -> AsyncStream<[ForwardRowState]> {
            let (stream, continuation) = AsyncStream.makeStream(of: [ForwardRowState].self)
            continuation.yield(rows)
            open.append(continuation)  // stays open: the demo session never ends
            return stream
        }
        func refresh(rebindAll: Bool) async {}
    }

    @MainActor
    static func session(for host: HostProfile) -> ForwardSession {
        var rules = host.forwards
        if rules.count < 3 {
            rules.append(PortForward(kind: .dynamic, localPort: 1080, label: "browse as the server"))
            rules.append(PortForward(localPort: 5432, destinationHost: "db.internal", destinationPort: 5432, label: "postgres"))
        }
        let rows = rules.enumerated().map { index, rule -> ForwardRowState in
            switch index {
            case 0: return ForwardRowState(rule: rule, state: .listening, activeConnections: 2, totalConnections: 7)
            case 1: return ForwardRowState(rule: rule, state: .listening, activeConnections: 0, totalConnections: 1,
                                           lastError: "The server would not forward to example.org:443: the server could not connect there (Connection refused).")
            default: return ForwardRowState(rule: rule, state: .failed("Port \(rule.localPort) is already in use on this device (another app, or another forward)."))
            }
        }
        return ForwardSession(hostID: host.id, hostName: host.displayName, rules: rules, source: Source(rows: rows))
    }
}

/// -debugJumpPrompt: the real prompt cards, as a jump host's sign-in shows them.
struct JumpPromptPreview: View {
    @State private var dismissed = false

    var body: some View {
        if !dismissed, let kind = LaunchOptions.jumpPrompt {
            switch kind {
            case "password":
                CredentialPromptView(
                    request: CredentialRequest(kind: .password, account: "admin@bastion.example.net", failure: nil, canSave: true,
                                               route: "Jump host for grafana"),
                    answer: { _ in dismissed = true })
            default:
                HostKeyPromptView(
                    request: HostKeyRequest(endpoint: "bastion.example.net",
                                            presented: HostKey(algorithm: "ssh-ed25519",
                                                               fingerprint: "SHA256:Jm3Pq8Tz1Lw6Hx4Ks9Vb2Nc7Fd5Rg0Ye3Ua8Io6Xp1"),
                                            previous: nil, route: "Jump host for grafana"),
                    answer: { _ in dismissed = true })
            }
        }
    }
}
#endif
