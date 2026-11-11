import SpliceTransport
import SwiftUI

/// What a session connects to.
enum SessionTarget: Identifiable, Equatable {
    case host(HostProfile)
    case demo

    var id: String {
        switch self {
        case .host(let host): return host.id.uuidString
        case .demo: return "demo"
        }
    }

    var title: String {
        switch self {
        case .host(let host): return host.name.isEmpty ? host.hostname : host.name
        case .demo: return "demo"
        }
    }
}

/// Owns one session and its host key prompter, and builds the transport factory
/// for the target. This is where SSH (or the demo) is chosen; the terminal screen
/// below it only sees `TerminalSession`.
@MainActor
final class SessionController: ObservableObject {
    let session: TerminalSession
    let prompter: HostKeyPrompter

    init(target: SessionTarget) {
        let prompter = HostKeyPrompter()
        self.prompter = prompter
        let factory: TransportFactory
        switch target {
        case .host(let host):
            let connector = SSHConnector(prompter: prompter, autoTrustNewKeys: LaunchOptions.autoTrustNew)
            factory = { size in try await connector.connect(host, size: size) }
        case .demo:
            let scenario = LaunchOptions.demoHostKey
            factory = { size in
                if let scenario {
                    try await Self.demoHostKeyCheck(scenario: scenario, prompter: prompter)
                }
                return DemoTransport(size: size)
            }
        }
        session = TerminalSession(title: target.title, initialInput: LaunchOptions.typeOnStart, factory: factory)
    }

    /// Runs the real trust prompt with sample keys before the demo starts, so the
    /// prompt can be seen and screenshotted without a server.
    private static func demoHostKeyCheck(scenario: String, prompter: HostKeyPrompter) async throws {
        let presented = HostKey(algorithm: "ssh-ed25519",
                                fingerprint: "SHA256:k3Yq0vXbP2mWn8Hc5rTzJ1aLd7Gf4eUi9oNsQw6BxEo")
        let known: HostKey? = scenario == "changed"
            ? HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:Zp4nR8tVw2Lc6Hy0Qm3Kd9Js5Fa1Xg7Bu4Ei8Oo2TrM")
            : nil
        let trusted = await HostKeyTrust.validate(
            presented: presented, known: known, endpoint: "demo.example.net",
            ask: { await prompter.ask($0) }, remember: { _ in })
        if !trusted { throw TransportError.hostKeyRejected }
    }

    func close() {
        prompter.answer(false)
        session.disconnect()
    }
}

struct SessionView: View {
    @StateObject private var controller: SessionController
    let onClose: () -> Void

    init(target: SessionTarget, onClose: @escaping () -> Void) {
        _controller = StateObject(wrappedValue: SessionController(target: target))
        self.onClose = onClose
    }

    var body: some View {
        SessionContent(session: controller.session, prompter: controller.prompter) {
            controller.close()
            onClose()
        }
        .onDisappear { controller.close() }
    }
}

private struct SessionContent: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var prompter: HostKeyPrompter
    let close: () -> Void

    var body: some View {
        TerminalScreen(session: session, inputEnabled: prompter.request == nil, onClose: close)
            .overlay {
                if let request = prompter.request {
                    HostKeyPromptView(request: request) { prompter.answer($0) }
                        .id(request.id)
                }
            }
    }
}
