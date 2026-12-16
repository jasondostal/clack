import ClackRex
import ClackTransport
import Combine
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

    /// Which host a session is to, for "that host already has a session open": a saved
    /// host by its id (whether opened from its card or resumed), a quick-connect host by
    /// its endpoint, protocol and sign-in choice, the demo as itself.
    var hostKey: String {
        switch self {
        case .host(let host): return "host-" + host.id.uuidString
        case .quick(let host): return Self.quickKey(host)
        case .resumed(let record):
            return record.isSavedHost ? "host-" + record.host.id.uuidString : Self.quickKey(record.host)
        case .demo: return "demo"
        }
    }

    /// Editing a saved host keeps its UUID. A tap should still use the
    /// newly chosen protocol, endpoint, credential and jump route.
    func canReturn(to other: SessionTarget) -> Bool {
        guard hostKey == other.hostKey else { return false }
        guard let a = login?.host, let b = other.login?.host else { return true }
        guard Self.quickKey(a) == Self.quickKey(b), a.jumpHostID == b.jumpHostID else { return false }
        if a.carrier == .rex { return true }
        if a.carrier == .ssh, a.agentForwarding != b.agentForwarding { return false }
        return a.startupCommand == b.startupCommand
    }

    private static func quickKey(_ host: HostProfile) -> String {
        let endpoint = HostKeyTrust.endpoint(hostname: host.hostname.lowercased(), port: host.port,
                                             username: host.username)
        let credential: String
        switch host.auth {
        case .password: credential = "password"
        case .key(let id): credential = id.uuidString
        }
        return "quick-\(host.carrier.rawValue)-\(credential)-\(endpoint)"
    }

    /// Keep a quick connection unsaved and a saved login associated with
    /// its credentials. Neither gets a startup command or agent forwarding.
    var rexSetupShell: SessionTarget? {
        switch self {
        case .host(let host) where host.carrier == .rex: return .host(host.openingWith(.ssh))
        case .quick(let host) where host.carrier == .rex: return .quick(host.openingWith(.ssh))
        default: return nil
        }
    }

    /// True when the carrier can't outlive iOS suspending the app (SSH and Rex): such a
    /// session gets the short background grace, then is closed (see SessionManager).
    var diesWhenSuspended: Bool {
        login?.host.carrier == .ssh || login?.host.carrier == .rex
    }
}

/// What a session that is not on screen is waiting for or has done, for the switcher
/// and the hosts screen. Cleared when the session is shown.
enum SessionAttention: Equatable, Comparable {
    /// The bell rang.
    case bell
    /// It ended (or failed) while away.
    case ended
    /// A question waits for an answer: a password or passphrase, the server's questions.
    case signIn
    /// A host key waits to be trusted (or refused).
    case hostKey
    /// A program on the server asks to sign with a forwarded key (the Allow card).
    case agentSign
    case rexPane
    /// A program reports that it is waiting in its own pane.
    case rexProgram

    private var rank: Int {
        switch self {
        case .bell: return 0
        case .ended: return 1
        case .rexPane: return 2
        case .rexProgram: return 3
        case .agentSign: return 4
        case .signIn: return 5
        case .hostKey: return 6
        }
    }

    static func < (a: SessionAttention, b: SessionAttention) -> Bool { a.rank < b.rank }

    /// True when the session can't go on until the user answers it.
    var isQuestion: Bool { self != .bell && self != .ended }

    /// "Needs you: host key", for the switcher and the hosts screen.
    var label: String {
        switch self {
        case .bell: return "Bell rang"
        case .ended: return "Ended while away"
        case .signIn: return "Needs you: sign in"
        case .hostKey: return "Needs you: host key"
        case .agentSign: return "Needs you: key use"
        case .rexPane: return "Choose a Rex pane"
        case .rexProgram: return "Needs input"
        }
    }
}

/// Owns one session for its whole life (not its screen's): the terminal session and
/// its terminal view, the prompters, the connector (with the secret typed for it, in
/// memory), and builds the transport factory for the target. This is where the carrier
/// (SSH, mosh, or the demo) is chosen; the terminal screen below it only sees
/// `TerminalSession`. `SessionManager` holds every open one.
@MainActor
final class SessionController: ObservableObject, Identifiable {
    let id = UUID()
    let session: TerminalSession
    let hostKeyPrompter: HostKeyPrompter
    let credentialPrompter: CredentialPrompter
    /// Agent forwarding for this session: its Allow card, indicator and use log.
    let agent = AgentSession()
    let rex = RexPrompter()
    let progress: ConnectProgress
    /// Looks after mosh sessions across suspension (SSH and the demo aren't attached).
    let resume: ResumeCoordinator
    let target: SessionTarget
    /// The terminal view, key row and OSC 7 folder, kept while the session is open.
    let terminal: TerminalHost
    var controls: TerminalControls { terminal.controls }
    let openedAt = Date()
    /// What it waits for or did while off screen (nil on screen).
    @Published private(set) var attention: SessionAttention?
    /// A program can unblock on its own, or remain blocked when we leave
    /// the pane again. Keep the server's live state separate from the bell.
    var visibleAttention: SessionAttention? {
        if !isOnScreen, session.state == .running, session.rexStatus?.state == .blocked,
           attention == nil || attention == .bell { return .rexProgram }
        return attention
    }
    /// Set when the app closed this SSH session because iOS was about to suspend the app
    /// (the ended card says so); cleared when it connects again.
    @Published private(set) var closedInBackground: Date?
    /// On screen now (the manager says).
    private(set) var isOnScreen = false
    /// Last time it was shown (the manager returns to the most recent of a host's sessions).
    private(set) var lastShown: Date
    private let connector: HostConnector?
    private var observers: Set<AnyCancellable> = []

    /// `title` names it in the bar and the switcher ("box", or "box 2" for a second
    /// session to the same host). `credentials` and `knownHosts` replace the Keychain
    /// and the known hosts file (tests).
    init(target: SessionTarget, title: String? = nil, carriers: CarrierConnectors = .live,
         credentials: (any CredentialSource)? = nil, knownHosts: KnownHostsStore? = nil,
         resume: ResumeCoordinator? = nil, initialInput: Data? = LaunchOptions.typeOnStart) {
        self.target = target
        lastShown = openedAt
        let hostKeyPrompter = HostKeyPrompter()
        let credentialPrompter = CredentialPrompter()
        let progress = ConnectProgress()
        self.hostKeyPrompter = hostKeyPrompter
        self.credentialPrompter = credentialPrompter
        self.progress = progress
        let resume = resume ?? .shared
        self.resume = resume
        let title = title ?? target.title
        let factory: TransportFactory
        switch target.login {
        case .some((let host, let isSaved)) where !Self.usesDemoTransport(for: target):
            let connector = HostConnector(
                credentials: credentials ?? CredentialStore.shared,
                knownHosts: knownHosts ?? .shared,
                carriers: carriers,
                canSaveSecrets: isSaved,
                askHostKey: { await hostKeyPrompter.ask($0) },
                askSecret: { await credentialPrompter.ask($0) })
            connector.autoTrustNewKeys = LaunchOptions.autoTrustNew
            connector.onStep = { progress.reached($0) }
            connector.agent = agent
            connector.selectRex = { [rex] browser in try await rex.choose(browser) }
            self.connector = connector
            factory = { size in try await connector.connect(host, size: size) }
        default:
            let (connector, demoFactory) = Self.demoFactory(hostKeyPrompter: hostKeyPrompter,
                                                            credentialPrompter: credentialPrompter,
                                                            progress: progress,
                                                            hostKeyScenario: Self.demoHostKeyScenario(for: target))
            self.connector = connector
            factory = demoFactory
        }
        session = TerminalSession(title: title, initialInput: initialInput,
                                  initialInputInterval: LaunchOptions.typeInterval,
                                  predictionMode: AppSettings.predictionMode(), factory: factory)
        terminal = TerminalHost(session: session)
        // Only mosh sessions can outlive the process; SSH ones aren't offered it.
        if case .resumed(let record) = target {
            resume.attach(session, context: ResumeContext(host: record.host, isSavedHost: record.isSavedHost,
                                                          title: record.title), resuming: record)
        } else if let login = target.login, login.host.carrier == .mosh {
            resume.attach(session, context: ResumeContext(host: login.host, isSavedHost: login.isSaved, title: title))
        }
        observe()
        #if DEBUG
        AgentLaunchOptions.applyDemo(to: agent, target: target)
        #endif
    }

    var title: String { session.title }

    // MARK: On screen or not

    /// The manager put it on screen, or took it off.
    func setOnScreen(_ onScreen: Bool) {
        isOnScreen = onScreen
        agent.setOnScreen(onScreen)
        if onScreen {
            lastShown = Date()
            if attention != nil { attention = nil }
        } else {
            terminal.leavingScreen()
            noteQuestions()
        }
    }

    private func observe() {
        hostKeyPrompter.$request.sink { [weak self] request in
            guard let self, !self.isOnScreen else { return }
            if request != nil { self.raise(.hostKey) } else { self.questionAnswered(.hostKey) }
        }.store(in: &observers)
        credentialPrompter.$request.sink { [weak self] request in
            guard let self, !self.isOnScreen else { return }
            if request != nil { self.raise(.signIn) } else { self.questionAnswered(.signIn) }
        }.store(in: &observers)
        rex.$request.sink { [weak self] request in
            guard let self, !self.isOnScreen else { return }
            if request != nil { self.raise(.rexPane) } else { self.questionAnswered(.rexPane) }
        }.store(in: &observers)
        agent.$prompt.sink { [weak self] prompt in
            guard let self, !self.isOnScreen else { return }
            if prompt != nil { self.raise(.agentSign) } else { self.questionAnswered(.agentSign) }
        }.store(in: &observers)
        session.$rexPane.compactMap { $0 }.sink { [weak self] pane in
            self?.rex.previous = pane
        }.store(in: &observers)
        session.$state.sink { [weak self] state in
            guard let self else { return }
            if case .ended = state {
                self.agent.connectionEnded()
                if !self.isOnScreen { self.raise(.ended) }
            } else if state == .connecting || state == .running {
                if self.closedInBackground != nil { self.closedInBackground = nil }
            }
        }.store(in: &observers)
        terminal.coordinator.onBell = { [weak self] in
            guard let self, !self.isOnScreen else { return }
            self.raise(.bell)
        }
    }

    /// A question already up when it went off screen.
    private func noteQuestions() {
        if hostKeyPrompter.request != nil { raise(.hostKey) } else if credentialPrompter.request != nil { raise(.signIn) }
        else if agent.prompt != nil { raise(.agentSign) }
        else if rex.request != nil { raise(.rexPane) }
    }

    private func raise(_ what: SessionAttention) {
        if let attention, attention >= what { return }
        attention = what
    }

    private func questionAnswered(_ what: SessionAttention) {
        guard attention == what else { return }
        attention = nil
        if case .ended = session.state { attention = .ended }
    }

    // MARK: Actions

    /// What the resume failure card's buttons do.
    var resumeActions: ResumeActions {
        let session = session, resume = resume
        return ResumeActions(retry: { resume.retry(session) },
                             startFresh: { resume.startFresh(session) },
                             keepForLater: { resume.keepForLater(session) })
    }

    /// Files for this session's host, starting in its terminal's working directory (an
    /// OSC 7 report) when there is one, with the secret typed for this session.
    func filesPanel(workingDirectory: String? = nil) -> SessionFilesPanel {
        SessionFilesPanel(target: SessionFiles.target(for: target),
                          handoff: SessionFiles.handoff(for: target, typedSecret: connector?.typedSecret,
                                                        workingDirectory: workingDirectory ?? controls.workingDirectory))
    }

    /// Whether Files is offered from this session now.
    var offersFiles: Bool { SessionFiles.isOffered(state: session.state) }

    /// Logs in again in the same terminal (scrollback stays), with the secret typed
    /// earlier if there was one; the host's startup command runs again (tmux attach).
    func reconnect() {
        session.reconnect()
    }

    /// The app is about to be suspended by iOS and this session's carrier can't live
    /// through that (SSH): close it cleanly now rather than leave a dead connection
    /// looking alive. The typed secret is kept, so Reconnect doesn't ask again.
    func closeForBackground(at date: Date = Date()) {
        guard target.diesWhenSuspended else { return }
        switch session.state {
        case .running, .connecting, .idle: break
        case .suspended, .resuming, .ended: return
        }
        hostKeyPrompter.answer(false)
        credentialPrompter.answer(nil)
        rex.cancel()
        session.disconnect()
        closedInBackground = date
    }

    /// Ends it for good: answers any open question with no, forgets the typed secret,
    /// closes the transport and tears the terminal down.
    func close() {
        hostKeyPrompter.answer(false)
        credentialPrompter.answer(nil)
        rex.cancel()
        connector?.forgetTypedSecret()
        session.disconnect()
        terminal.close()
    }

    /// The secret typed for this session, if any (tests).
    var typedSecret: String? { connector?.typedSecret }

    // MARK: Demo

    /// Debug: -debugDemoHosts puts saved hosts on the demo transport (no network).
    private static func usesDemoTransport(for target: SessionTarget) -> Bool {
        #if DEBUG
        if LaunchOptions.demoHosts, case .host = target { return true }
        #endif
        return false
    }

    /// The host key question the demo asks first: -demoHostKey, or (debug) a new key for
    /// the host named by -debugAttention.
    private static func demoHostKeyScenario(for target: SessionTarget) -> String? {
        #if DEBUG
        if let name = LaunchOptions.attentionHost, case .host(let host) = target {
            return host.name == name || host.hostname == name ? "new" : nil
        }
        #endif
        return LaunchOptions.demoHostKey
    }

    /// The demo session, optionally preceded by the real host key prompt
    /// (-demoHostKey) and the real password prompt (-demoAuth), so both can be
    /// seen and screenshotted without a server.
    private static func demoFactory(hostKeyPrompter: HostKeyPrompter, credentialPrompter: CredentialPrompter,
                                    progress: ConnectProgress, hostKeyScenario: String?)
        -> (HostConnector?, TransportFactory) {
        let scenario = hostKeyScenario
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

/// One open session on screen: its terminal, its questions (host key, sign-in), Files
/// over it, and the session menu (switch, hosts, Files, new session, end). Leaving this
/// screen does not end the session: `SessionManager` holds it.
struct SessionView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var manager: SessionManager

    var body: some View {
        SessionContent(controller: controller, session: controller.session,
                       hostKeyPrompter: controller.hostKeyPrompter,
                       credentialPrompter: controller.credentialPrompter, rex: controller.rex,
                       manager: manager)
    }
}

private struct SessionContent: View {
    let controller: SessionController
    @ObservedObject var session: TerminalSession
    @ObservedObject var hostKeyPrompter: HostKeyPrompter
    @ObservedObject var credentialPrompter: CredentialPrompter
    @ObservedObject var rex: RexPrompter
    @EnvironmentObject private var activity: HostActivityStore
    @ObservedObject var manager: SessionManager

    /// Files, open over the terminal (which keeps running underneath).
    @State private var filesPanel: SessionFilesPanel?
    /// The port forwards panel, open over the terminal.
    @State private var forwardsHost: HostProfile?
    @ObservedObject private var forwardsRegistry = ForwardsRegistry.shared
    @State private var debugFilesClosed = false
    @StateObject private var menu = SessionMenu()
    @State private var confirmation: ConfirmationRequest?
    @Environment(\.palette) private var p

    /// -debugSessionFiles <url>: stands in for the terminal's OSC 7 report.
    private static var debugWorkingDirectory: String? {
        #if DEBUG
        if let flag = LaunchOptions.sessionFiles, !LaunchOptions.isFlag(flag) { return flag }
        #endif
        return nil
    }

    private var target: SessionTarget { controller.target }

    private var browseRexPanes: (() -> Void)? {
        guard session.state == .running, session.rexPane != nil else { return nil }
        return {
            if manager.openAnother(from: controller) == .full {
                // The menu offers the open tabs, the limit and Detach together.
                menu.open(controller.controls)
            }
        }
    }

    private var openSSH: (() -> Void)? {
        guard let shell = target.rexSetupShell, manager.sessions.count < SessionManager.limit else { return nil }
        return { manager.open(shell, newSession: true) }
    }

    private var lastRexLocation: RexLocation? {
        if case .host(let host) = target { return activity.lastRexPane[host.id] }
        return nil
    }

    /// Offered while this session's host has forwards running.
    private var openForwards: (() -> Void)? {
        guard let host = target.login?.host, forwardsRegistry.session(for: host.id) != nil else { return nil }
        return {
            menu.close(keyboardBack: false)
            forwardsHost = host
        }
    }

    /// Find in the scrollback: the bar takes the keyboard the menu put away.
    private func openFind() {
        menu.close(keyboardBack: false)
        controller.terminal.find.open()
    }

    private func openFiles() {
        menu.close(keyboardBack: false)
        filesPanel = controller.filesPanel(workingDirectory: Self.debugWorkingDirectory)
    }

    /// Files opened from the menu, which had put the keyboard away: back up with the terminal.
    private func keyboardBackAfterFiles() {
        let controls = controller.controls
        guard controls.keyboardLent else { return }
        controls.keyboardLent = false
        controls.restoreKeyboard()
    }

    /// Ending a live session asks once (it isn't on its way out by itself); a session
    /// that is already over closes at once.
    private func requestEnd() {
        menu.close(keyboardBack: false)
        guard SessionManager.isLive(controller) else {
            manager.end(controller.id)
            return
        }
        confirmation = SessionManager.endConfirmation(for: controller) { [manager, controller] in
            manager.end(controller.id)
        }
    }

    var body: some View {
        TerminalScreen(session: session, terminal: controller.terminal, controls: controller.controls,
                       carrierLabel: target.carrierLabel, endpoint: target.endpoint, progress: controller.progress,
                       rex: rex,
                       inputEnabled: hostKeyPrompter.request == nil && credentialPrompter.request == nil
                           && rex.request == nil && !menu.isOpen && confirmation == nil,
                       resumeActions: controller.resumeActions,
                       endedNote: controller.closedInBackground == nil ? nil :
                           (target.login?.host.carrier == .rex ? .rexDetached : .closedInBackground),
                       othersNeedingAttention: manager.attentionCount(excluding: controller.id),
                       onMenu: { menu.isOpen ? menu.close() : menu.open(controller.controls) },
                       onHosts: { manager.leave() },
                       onRexPanes: browseRexPanes,
                       onFiles: SessionFiles.isOffered(state: session.state) ? { _ in openFiles() } : nil,
                       onSwipe: { forward in manager.showNeighbour(forward: forward) },
                       openSSH: openSSH, onClose: { manager.cancelOpening(controller) })
            .accessibilityHidden(menu.isOpen || rex.request != nil || credentialPrompter.request != nil ||
                                 hostKeyPrompter.request != nil || controller.agent.prompt != nil)
            .overlay {
                SessionMenuOverlay(menu: menu, manager: manager, current: controller,
                                   files: SessionFiles.isOffered(state: session.state) ? openFiles : nil,
                                   forwards: openForwards, find: openFind, end: requestEnd)
            }
            .confirmationPanel($confirmation)
            #if DEBUG
            .task { await applyDebugMenu() }
            #endif
            .sheet(item: $forwardsHost, onDismiss: keyboardBackAfterFiles) { host in
                ForwardsPanelView(host: host)
                    .environment(\.palette, p)
                    .presentationBackground(p.canvas.color)
            }
            .sheet(item: $filesPanel, onDismiss: keyboardBackAfterFiles) { panel in
                FileBrowserView(target: panel.target, handoff: panel.handoff, locate: session.locateFilesDirectory)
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
            .overlay { AgentSessionOverlay(agent: controller.agent) }
            .overlay {
                if let request = hostKeyPrompter.request {
                    HostKeyPromptView(request: request) { hostKeyPrompter.answer($0) }
                        .id(request.id)
                } else if let request = credentialPrompter.request {
                    CredentialPromptView(request: request) { credentialPrompter.answer($0) }
                        .id(request.id)
                } else if let browser = rex.request {
                    RexPicker(host: target.title, browser: browser, sessions: rex.listing ?? browser.sessions,
                              origin: manager.origin(of: controller)?.session.rexPane,
                              lastOpened: lastRexLocation,
                              returning: rex.previous.flatMap(RexLocation.init) ?? rex.returnTo,
                              isOpen: { manager.openPane($0, from: target) != nil },
                              close: { manager.cancelOpening(controller) },
                              choose: chooseRex)
                }
            }
    }

    private func chooseRex(_ selection: RexSelection) {
        if case .attach(let pane) = selection, let open = manager.openPane(pane, from: target) {
            manager.show(open.id)
            manager.end(controller.id)
        } else {
            rex.answer(selection)
        }
    }

    #if DEBUG
    private static var debugFilesPressed = false
    private static var debugMenuShown = false

    /// -debugSessionFiles: open Files once, ~3 s after the session runs (time for a
    /// working directory typed with -debugType to be reported). -debugSessionMenu: open
    /// the session menu (and with -debugEndSession, ask to end the session).
    private func applyDebugMenu() async {
        if LaunchOptions.sessionFiles != nil, !Self.debugFilesPressed {
            for _ in 0..<300 where session.state != .running { try? await Task.sleep(nanoseconds: 100_000_000) }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Self.debugFilesPressed, session.state == .running else { return }
            Self.debugFilesPressed = true
            openFiles()
        }
        if LaunchOptions.sessionMenu, !Self.debugMenuShown {
            Self.debugMenuShown = true
            try? await Task.sleep(nanoseconds: UInt64((LaunchOptions.sessionMenuAfter ?? 2.5) * 1_000_000_000))
            if LaunchOptions.endSession {
                requestEnd()
            } else {
                menu.open(controller.controls)
            }
        }
    }
    #endif
}

/// Whether the session menu is open. The keyboard goes down while it is (typing would go
/// to the terminal underneath) and comes back when it closes, if it was up.
@MainActor
final class SessionMenu: ObservableObject {
    @Published private(set) var isOpen = false
    private var keyboardWasUp = false
    private weak var controls: TerminalControls?

    func open(_ controls: TerminalControls) {
        guard !isOpen else { return }
        self.controls = controls
        let view = controls.view
        // An open find bar closes first; the keyboard it borrowed counts as the terminal's.
        keyboardWasUp = (view?.isFirstResponder ?? false) || controls.closeFindForPanel()
        controls.keyboardLent = keyboardWasUp
        if keyboardWasUp { _ = view?.resignFirstResponder() }
        isOpen = true
    }

    /// `keyboardBack` false: something else takes over (Files, another session, the
    /// hosts screen); the keyboard stays lent, so it comes back with this session.
    func close(keyboardBack: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        guard keyboardBack, keyboardWasUp else { return }
        controls?.keyboardLent = false
        keyboardWasUp = false
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.controls?.view, view.window != nil else { return }
            _ = view.becomeFirstResponder()
        }
    }
}
