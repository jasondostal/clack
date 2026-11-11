import ClackTransport
import SwiftUI

/// What a session connects to.
enum SessionTarget: Identifiable, Equatable {
    /// A saved host.
    case host(HostProfile)
    /// A one-off connection from quick connect (not saved).
    case quick(HostProfile)
    /// A suspended mosh session kept from an earlier process, continued in a fresh terminal.
    case resumed(SuspendedSession)
    case demo

    var id: String {
        switch self {
        case .host(let host): return host.id.uuidString
        case .quick(let host): return "quick-" + host.id.uuidString
        case .resumed(let record): return "resumed-" + record.id.uuidString
        case .demo: return "demo"
        }
    }

    var title: String {
        switch self {
        case .host(let host): return host.name.isEmpty ? host.hostname : host.name
        case .quick(let host): return HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
        case .resumed(let record): return record.title
        case .demo: return "demo"
        }
    }

    /// user@host:port, for the connecting and ended cards (nil for the demo).
    var endpoint: String? {
        switch self {
        case .host(let host), .quick(let host):
            return HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
        case .resumed(let record): return record.endpoint
        case .demo: return nil
        }
    }

    /// What the session bar shows as the carrier.
    var carrierLabel: String {
        switch self {
        case .host(let host), .quick(let host): return host.carrier.rawValue
        case .resumed(let record): return record.host.carrier.rawValue
        case .demo: return "demo"
        }
    }

    /// The host to log in to, and whether it is a saved one (nil for the demo).
    var login: (host: HostProfile, isSaved: Bool)? {
        switch self {
        case .host(let host): return (host, true)
        case .quick(let host): return (host, false)
        case .resumed(let record): return (record.host, record.isSavedHost)
        case .demo: return nil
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
    let progress: ConnectProgress
    /// Looks after mosh sessions across suspension (SSH and the demo aren't attached).
    let resume: ResumeCoordinator
    let target: SessionTarget
    private let connector: HostConnector?

    init(target: SessionTarget, carriers: CarrierConnectors = .live, resume: ResumeCoordinator? = nil) {
        self.target = target
        let hostKeyPrompter = HostKeyPrompter()
        let credentialPrompter = CredentialPrompter()
        let progress = ConnectProgress()
        self.hostKeyPrompter = hostKeyPrompter
        self.credentialPrompter = credentialPrompter
        self.progress = progress
        let resume = resume ?? .shared
        self.resume = resume
        let factory: TransportFactory
        switch target.login {
        case .some((let host, let isSaved)):
            let connector = HostConnector(
                carriers: carriers,
                canSaveSecrets: isSaved,
                askHostKey: { await hostKeyPrompter.ask($0) },
                askSecret: { await credentialPrompter.ask($0) })
            connector.autoTrustNewKeys = LaunchOptions.autoTrustNew
            connector.onStep = { progress.reached($0) }
            self.connector = connector
            factory = { size in try await connector.connect(host, size: size) }
        case .none:
            let (connector, demoFactory) = Self.demoFactory(hostKeyPrompter: hostKeyPrompter,
                                                            credentialPrompter: credentialPrompter,
                                                            progress: progress)
            self.connector = connector
            factory = demoFactory
        }
        session = TerminalSession(title: target.title, initialInput: LaunchOptions.typeOnStart,
                                  initialInputInterval: LaunchOptions.typeInterval,
                                  predictionMode: AppSettings.predictionMode(), factory: factory)
        // Only mosh sessions can outlive the process; SSH ones aren't offered it.
        if case .resumed(let record) = target {
            resume.attach(session, context: ResumeContext(host: record.host, isSavedHost: record.isSavedHost,
                                                          title: record.title), resuming: record)
        } else if let login = target.login, login.host.carrier == .mosh {
            resume.attach(session, context: ResumeContext(host: login.host, isSavedHost: login.isSaved, title: target.title))
        }
    }

    /// What the resume failure card's buttons do.
    var resumeActions: ResumeActions {
        let session = session, resume = resume
        return ResumeActions(retry: { resume.retry(session) },
                             startFresh: { resume.startFresh(session) },
                             keepForLater: { resume.keepForLater(session) })
    }

    /// Files for this session's host, starting in the terminal's working directory
    /// (an OSC 7 report) when there is one, with the secret typed for this session.
    func filesPanel(workingDirectory: String?) -> SessionFilesPanel {
        SessionFilesPanel(target: SessionFiles.target(for: target),
                          handoff: SessionFiles.handoff(for: target, typedSecret: connector?.typedSecret,
                                                        workingDirectory: workingDirectory))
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
    private static func demoFactory(hostKeyPrompter: HostKeyPrompter, credentialPrompter: CredentialPrompter,
                                    progress: ConnectProgress)
        -> (HostConnector?, TransportFactory) {
        let scenario = LaunchOptions.demoHostKey
        let stall = LaunchOptions.demoStall ? DemoTransport.StallScript.screenshot : nil
        let echo = LaunchOptions.demoEchoDelay.map {
            DemoTransport.EchoScript(delay: $0, flagged: LaunchOptions.demoPredictFlagged)
        }
        let makeDemo: @Sendable (TerminalSize) -> DemoTransport = { DemoTransport(size: $0, stall: stall, echo: echo) }

        guard let auth = LaunchOptions.demoAuth else {
            let factory: TransportFactory = { size in
                progress.reached(.connecting)
                try await demoConnectHold(progress: progress)
                if let scenario {
                    progress.reached(.verifyingHostKey)
                    try await demoHostKeyCheck(scenario: scenario, prompter: hostKeyPrompter)
                }
                return makeDemo(size)
            }
            return (nil, factory)
        }

        if auth == "questions" || auth == "questions-rejected" {
            return demoQuestions(rejected: auth == "questions-rejected", hostKeyPrompter: hostKeyPrompter,
                                 credentialPrompter: credentialPrompter, progress: progress, makeDemo: makeDemo)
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
        connector.onStep = { progress.reached($0) }
        let host = HostProfile(name: "demo", hostname: "demo.example.net", username: "demo", auth: .password)
        return (connector, { size in try await connector.connect(host, size: size) })
    }

    /// -demoAuth questions|questions-rejected: a "server" that asks its own questions
    /// (keyboard-interactive: a password and a one-time code, with an instruction),
    /// through the real responder and prompt card. Its saved password doesn't answer a
    /// round of two questions; "rejected" shows the card as after a turned-down try.
    private static func demoQuestions(rejected: Bool, hostKeyPrompter: HostKeyPrompter,
                                      credentialPrompter: CredentialPrompter, progress: ConnectProgress,
                                      makeDemo: @escaping @Sendable (TerminalSize) -> DemoTransport)
        -> (HostConnector?, TransportFactory) {
        let demoConnect: CarrierConnect = { _, _, size, _, _ in
            guard let responder = KeyboardInteractive.responder else {
                throw TransportError.authFailed("The demo server asks questions and nothing can answer them.")
            }
            let challenge = KeyboardInteractiveChallenge(
                name: "", instruction: "A code was sent to the phone ending in 42.",
                prompts: [.init(text: "Password: ", echo: false), .init(text: "Verification code: ", echo: true)],
                attempt: rejected ? 2 : 1, round: 1)
            _ = try await responder(challenge)
            return makeDemo(size)
        }
        let host = HostProfile(name: "demo", hostname: "demo.example.net", username: "demo", auth: .password)
        let connector = HostConnector(
            credentials: InMemoryCredentials(passwords: [host.id: "demo"]),
            knownHosts: KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("clack-demo")),
            carriers: CarrierConnectors(ssh: demoConnect, mosh: demoConnect),
            canSaveSecrets: true,
            askHostKey: { await hostKeyPrompter.ask($0) },
            askSecret: { await credentialPrompter.ask($0) })
        connector.onStep = { progress.reached($0) }
        return (connector, { size in try await connector.connect(host, size: size) })
    }

    /// -debugConnectHold <step>: walk the demo's connect through the steps a real one
    /// shows, a beat each, and stay at the named one (the connecting card's screenshot).
    private static func demoConnectHold(progress: ConnectProgress) async throws {
        guard let hold = LaunchOptions.connectHold else { return }
        let target: ConnectStep
        switch hold {
        case "hostKey": target = .verifyingHostKey
        case "authenticating", "fail": target = .authenticating
        default: target = .connecting
        }
        for step in ConnectStep.allCases where step <= target {
            progress.reached(step)
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        if hold == "fail" {
            throw TransportError.authFailed("Permission denied (publickey,password). (demo)")
        }
        try await Task.sleep(nanoseconds: 600_000_000_000)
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
    /// Called each time the session gets as far as running (last-connected time).
    let onRunning: () -> Void
    /// Called with whether the session ever got as far as running.
    let onClose: (_ didRun: Bool) -> Void

    init(target: SessionTarget, onRunning: @escaping () -> Void = {}, onClose: @escaping (_ didRun: Bool) -> Void) {
        self.target = target
        _controller = StateObject(wrappedValue: SessionController(target: target))
        self.onRunning = onRunning
        self.onClose = onClose
    }

    var body: some View {
        SessionContent(session: controller.session,
                       hostKeyPrompter: controller.hostKeyPrompter,
                       credentialPrompter: controller.credentialPrompter,
                       progress: controller.progress,
                       carrierLabel: target.carrierLabel,
                       endpoint: target.endpoint,
                       resumeActions: controller.resumeActions,
                       files: { [controller] in controller.filesPanel(workingDirectory: $0) }) {
            let didRun = controller.session.hasRun
            controller.close()
            onClose(didRun)
        }
        .onReceive(controller.session.$state) { state in
            if state == .running { onRunning() }
        }
        .onDisappear { controller.close() }
    }
}

private struct SessionContent: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var hostKeyPrompter: HostKeyPrompter
    @ObservedObject var credentialPrompter: CredentialPrompter
    let progress: ConnectProgress
    let carrierLabel: String
    let endpoint: String?
    let resumeActions: ResumeActions
    /// Builds the Files panel for the terminal's working directory.
    let files: (_ workingDirectory: String?) -> SessionFilesPanel
    let close: () -> Void

    /// Files, open over the terminal (which keeps running underneath).
    @State private var filesPanel: SessionFilesPanel?
    @State private var debugFilesClosed = false
    @Environment(\.palette) private var p

    /// -debugSessionFiles <url>: stands in for the terminal's OSC 7 report.
    private static var debugWorkingDirectory: String? {
        #if DEBUG
        if let flag = LaunchOptions.sessionFiles, !LaunchOptions.isFlag(flag) { return flag }
        #endif
        return nil
    }

    var body: some View {
        TerminalScreen(session: session, carrierLabel: carrierLabel, endpoint: endpoint, progress: progress,
                       inputEnabled: hostKeyPrompter.request == nil && credentialPrompter.request == nil,
                       resumeActions: resumeActions,
                       onFiles: SessionFiles.isOffered(state: session.state)
                           ? { filesPanel = files(Self.debugWorkingDirectory ?? $0) } : nil,
                       onClose: close)
            .sheet(item: $filesPanel) { panel in
                FileBrowserView(target: panel.target, handoff: panel.handoff)
                    .environment(\.palette, p)
                    .presentationBackground(p.canvas.color)
            }
            #if DEBUG
            .onChange(of: filesPanel?.id) { _, id in
                // -debugSessionFilesClose <s>: close Files again, back to the terminal.
                guard id != nil, !debugFilesClosed, let after = LaunchOptions.sessionFilesCloseAfter else { return }
                debugFilesClosed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { filesPanel = nil }
            }
            #endif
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
