import ClackTransport
import SwiftUI

/// What a session connects to.
enum SessionTarget: Identifiable, Equatable {
    /// A saved host.
    case host(HostProfile)
    /// A one-off connection from quick connect (not saved).
    case quick(HostProfile)
    case demo

    var id: String {
        switch self {
        case .host(let host): return host.id.uuidString
        case .quick(let host): return "quick-" + host.id.uuidString
        case .demo: return "demo"
        }
    }

    var title: String {
        switch self {
        case .host(let host): return host.name.isEmpty ? host.hostname : host.name
        case .quick(let host): return HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
        case .demo: return "demo"
        }
    }

    /// What the session bar shows as the carrier.
    var carrierLabel: String {
        switch self {
        case .host(let host), .quick(let host): return host.carrier.rawValue
        case .demo: return "demo"
        }
    }
}

/// Owns one session and its prompters, and builds the transport factory for the
/// target. This is where the carrier (SSH, mosh, or the demo) is chosen; the
/// terminal screen below it only sees `TerminalSession`.
@MainActor
final class SessionController: ObservableObject {
    let session: TerminalSession
    let hostKeyPrompter: HostKeyPrompter
    let credentialPrompter: CredentialPrompter
    private let connector: HostConnector?

    init(target: SessionTarget, carriers: CarrierConnectors = .live) {
        let hostKeyPrompter = HostKeyPrompter()
        let credentialPrompter = CredentialPrompter()
        self.hostKeyPrompter = hostKeyPrompter
        self.credentialPrompter = credentialPrompter
        let factory: TransportFactory
        switch target {
        case .host(let host), .quick(let host):
            var isSaved = false
            if case .host = target { isSaved = true }
            let connector = HostConnector(
                carriers: carriers,
                canSaveSecrets: isSaved,
                askHostKey: { await hostKeyPrompter.ask($0) },
                askSecret: { await credentialPrompter.ask($0) })
            connector.autoTrustNewKeys = LaunchOptions.autoTrustNew
            self.connector = connector
            factory = { size in try await connector.connect(host, size: size) }
        case .demo:
            let (connector, demoFactory) = Self.demoFactory(hostKeyPrompter: hostKeyPrompter,
                                                            credentialPrompter: credentialPrompter)
            self.connector = connector
            factory = demoFactory
        }
        session = TerminalSession(title: target.title, initialInput: LaunchOptions.typeOnStart,
                                  initialInputInterval: LaunchOptions.typeInterval,
                                  predictionMode: AppSettings.predictionMode(), factory: factory)
    }

    func close() {
        hostKeyPrompter.answer(false)
        credentialPrompter.answer(nil)
        connector?.forgetTypedSecret()
        session.disconnect()
    }

    // MARK: Demo

    /// The demo session, optionally preceded by the real host key prompt
    /// (-demoHostKey) and the real password prompt (-demoAuth), so both can be
    /// seen and screenshotted without a server.
    private static func demoFactory(hostKeyPrompter: HostKeyPrompter, credentialPrompter: CredentialPrompter)
        -> (HostConnector?, TransportFactory) {
        let scenario = LaunchOptions.demoHostKey
        let stall = LaunchOptions.demoStall ? DemoTransport.StallScript.screenshot : nil
        let echo = LaunchOptions.demoEchoDelay.map {
            DemoTransport.EchoScript(delay: $0, flagged: LaunchOptions.demoPredictFlagged)
        }
        let makeDemo: @Sendable (TerminalSize) -> DemoTransport = { DemoTransport(size: $0, stall: stall, echo: echo) }

        guard let auth = LaunchOptions.demoAuth else {
            let factory: TransportFactory = { size in
                if let scenario {
                    try await demoHostKeyCheck(scenario: scenario, prompter: hostKeyPrompter)
                }
                return makeDemo(size)
            }
            return (nil, factory)
        }

        // A password host whose "server" accepts only "demo". With -demoAuth rejected
        // the first answer is a wrong password typed for you, so the retry prompt shows.
        let demoConnect: CarrierConnect = { _, credential, size, _, _ in
            guard case .password("demo") = credential else {
                throw TransportError.authFailed("Permission denied: the server rejected the password for demo.")
            }
            return makeDemo(size)
        }
        var autoWrong = auth == "rejected"
        let connector = HostConnector(
            credentials: InMemoryCredentials(),
            knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("clack-demo")),
            carriers: CarrierConnectors(ssh: demoConnect, mosh: demoConnect),
            canSaveSecrets: true,
            askHostKey: { await hostKeyPrompter.ask($0) },
            askSecret: { request in
                if autoWrong {
                    autoWrong = false
                    return CredentialAnswer(secret: "wrong", save: false)
                }
                return await credentialPrompter.ask(request)
            })
        let host = HostProfile(name: "demo", hostname: "demo.example.net", username: "demo", auth: .password)
        return (connector, { size in try await connector.connect(host, size: size) })
    }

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
}

/// Secrets held in memory only (the demo's password flow, tests).
final class InMemoryCredentials: CredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [UUID: String] = [:]
    private var keys: [UUID: StoredKeyMaterial] = [:]

    init(passwords: [UUID: String] = [:], keys: [UUID: StoredKeyMaterial] = [:]) {
        self.passwords = passwords
        self.keys = keys
    }

    func password(hostID: UUID) async throws -> String? { lock.withLock { passwords[hostID] } }
    func setPassword(_ password: String, hostID: UUID) async throws { lock.withLock { passwords[hostID] = password } }
    func keyMaterial(id: UUID) async throws -> StoredKeyMaterial? { lock.withLock { keys[id] } }
    func setPassphrase(_ passphrase: String, keyID: UUID) async throws {
        lock.withLock { keys[keyID]?.passphrase = passphrase }
    }
}

struct SessionView: View {
    let target: SessionTarget
    @StateObject private var controller: SessionController
    /// Called with whether the session ever got as far as running.
    let onClose: (_ didRun: Bool) -> Void

    init(target: SessionTarget, onClose: @escaping (_ didRun: Bool) -> Void) {
        self.target = target
        _controller = StateObject(wrappedValue: SessionController(target: target))
        self.onClose = onClose
    }

    var body: some View {
        SessionContent(session: controller.session,
                       hostKeyPrompter: controller.hostKeyPrompter,
                       credentialPrompter: controller.credentialPrompter,
                       carrierLabel: target.carrierLabel) {
            let didRun = controller.session.hasRun
            controller.close()
            onClose(didRun)
        }
        .onDisappear { controller.close() }
    }
}

private struct SessionContent: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var hostKeyPrompter: HostKeyPrompter
    @ObservedObject var credentialPrompter: CredentialPrompter
    let carrierLabel: String
    let close: () -> Void

    var body: some View {
        TerminalScreen(session: session, carrierLabel: carrierLabel,
                       inputEnabled: hostKeyPrompter.request == nil && credentialPrompter.request == nil,
                       onClose: close)
            .overlay {
                if let request = hostKeyPrompter.request {
                    HostKeyPromptView(request: request) { hostKeyPrompter.answer($0) }
                        .id(request.id)
                } else if let request = credentialPrompter.request {
                    CredentialPromptView(request: request) { credentialPrompter.answer($0) }
                        .id(request.id)
                }
            }
    }
}
