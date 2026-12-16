@testable import ClackRex
import ClackTransport
import XCTest
@testable import Clack

// Several open sessions held by the app (SessionManager), not by the screen: open, leave
// and return, one per host unless asked, the cap, ending, switching, what off-screen
// sessions wait for, the SSH background grace and Reconnect, per-session Files and
// snippets, and several mosh sessions suspended together and restored after a kill.

/// Connects every carrier to a transport the test chooses, recording each call.
private final class SessionCarriers: @unchecked Sendable {
    struct Call { var host: HostProfile; var credential: Credential }
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _transports: [any TerminalTransport] = []
    var calls: [Call] { lock.withLock { _calls } }
    var transports: [any TerminalTransport] { lock.withLock { _transports } }
    /// Makes each connection's transport (default: a capturing one).
    var make: @Sendable (HostProfile) -> any TerminalTransport = { _ in CapturingTransport() }
    /// Presents this host key and fails if it isn't trusted (nil: no host key check).
    var hostKey: HostKey?

    var connectors: CarrierConnectors {
        let connect: CarrierConnect = { [self] host, credential, _, known, validate in
            if let key = hostKey {
                guard await validate(key, known) else { throw TransportError.hostKeyRejected }
            }
            let transport = make(host)
            lock.withLock {
                _calls.append(Call(host: host, credential: credential))
                _transports.append(transport)
            }
            return transport
        }
        return CarrierConnectors(ssh: connect, mosh: connect, rex: { _ in connect })
    }
}

@MainActor
private func waitUntil(timeout: TimeInterval = 3, _ what: String = "", file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { XCTFail("timed out waiting: \(what)", file: file, line: line); return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

private let size = TerminalSize(cols: 40, rows: 12)

@MainActor
final class SessionManagerTests: XCTestCase {
    private var carriers: SessionCarriers!
    private var credentials: InMemoryCredentials!
    private var storage: MemoryResumeStorage!
    private var engine: FakeResumeEngine!
    private var coordinator: ResumeCoordinator!
    private var manager: SessionManager!
    private var knownHosts: KnownHostsStore!

    private let box = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .password,
                                  startupCommand: "tmux new -A -s main")
    private let nas = HostProfile(name: "nas", hostname: "nas.example", username: "me", auth: .password)

    override func setUp() async throws {
        carriers = SessionCarriers()
        credentials = InMemoryCredentials(passwords: [box.id: "saved", nas.id: "saved"])
        storage = MemoryResumeStorage()
        engine = FakeResumeEngine()
        coordinator = ResumeCoordinator(storage: storage, engine: engine, contactTimeout: 7)
        knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("clack-sessions-" + UUID().uuidString))
        manager = makeManager(coordinator: coordinator)
    }

    func testQuickConnectOnlyReusesTheRequestedLogin() {
        let original = SessionTarget.quick(box).hostKey
        var alternate = box
        alternate.hostname = box.hostname.uppercased()
        XCTAssertEqual(original, SessionTarget.quick(alternate).hostKey)
        alternate.username = box.username.uppercased()
        XCTAssertNotEqual(original, SessionTarget.quick(alternate).hostKey)
        alternate = box
        alternate.carrier = .mosh
        XCTAssertNotEqual(original, SessionTarget.quick(alternate).hostKey)
        alternate = box
        alternate.auth = .key(id: UUID())
        XCTAssertNotEqual(original, SessionTarget.quick(alternate).hostKey)
    }

    private func makeManager(coordinator: ResumeCoordinator) -> SessionManager {
        let carriers = carriers!, credentials = credentials!, knownHosts = knownHosts!
        return SessionManager(resume: coordinator) { target, title in
            SessionController(target: target, title: title, carriers: carriers.connectors, credentials: credentials,
                              knownHosts: knownHosts, resume: coordinator, initialInput: nil)
        }
    }

    /// Opens on screen and gives it a terminal size (the screen would), until running.
    @discardableResult
    private func openRunning(_ target: SessionTarget, newSession: Bool = false) async throws -> SessionController {
        let result = manager.open(target, newSession: newSession)
        let id: UUID
        switch result {
        case .opened(let new), .returned(let new): id = new
        case .full: XCTFail("full"); throw CancellationError()
        }
        let controller = try XCTUnwrap(manager.controller(id))
        controller.session.terminalResized(size)
        try await waitUntil("running") { controller.session.state == .running }
        return controller
    }

    // MARK: Open, leave, return

    func testLeavingKeepsTheSessionAndOpeningTheHostReturnsToIt() async throws {
        let first = try await openRunning(.host(box))
        XCTAssertEqual(manager.visibleID, first.id)
        manager.leave()
        XCTAssertNil(manager.visibleID, "back on the hosts screen")
        XCTAssertEqual(first.session.state, .running, "still connected")
        XCTAssertEqual(manager.sessions.map(\.id), [first.id])

        let again = manager.open(.host(box))
        XCTAssertEqual(again, .returned(first.id), "the same session, not a second one")
        XCTAssertEqual(manager.visibleID, first.id)
        XCTAssertEqual(carriers.calls.count, 1, "no second login")
        XCTAssertFalse(first.terminal.isClosed)
    }

    func testOpenWithReusesTheLoginNotCommandsOrForwarding() {
        var saved = box
        saved.carrier = .rex
        saved.auth = .key(id: UUID())
        saved.agentForwarding = AgentForwarding(isEnabled: true)
        saved.forwards = [PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80)]
        saved.jumpHostID = UUID()
        for choice in [Carrier.ssh, .mosh] {
            let one = saved.openingWith(choice)
            XCTAssertEqual(one.carrier, choice)
            XCTAssertEqual(one.id, saved.id)
            XCTAssertEqual(one.auth, saved.auth)
            XCTAssertEqual(one.jumpHostID, saved.jumpHostID)
            XCTAssertNil(one.startupCommand)
            XCTAssertEqual(one.agentForwarding, .off)
            XCTAssertTrue(one.forwards.isEmpty)
        }
        XCTAssertEqual(saved.openingWith(.rex), saved)
        XCTAssertEqual(SessionTarget.host(saved).rexSetupShell, .host(saved.openingWith(.ssh)))
        XCTAssertEqual(SessionTarget.quick(saved).rexSetupShell, .quick(saved.openingWith(.ssh)))
        XCTAssertNil(SessionTarget.host(box).rexSetupShell)
        XCTAssertNil(SessionTarget.demo.rexSetupShell)
        XCTAssertNotNil(saved.startupCommand)
        XCTAssertTrue(saved.agentForwarding.isEnabled)
        XCTAssertEqual(saved.forwards.count, 1)
    }

    func testOpenWithKeepsTheDefaultAndAllThreeConnectionsSeparate() async throws {
        var saved = box
        saved.carrier = .mosh
        let mosh = try await openRunning(.host(saved))
        let rex = try await openRunning(.host(saved.openingWith(.rex)))
        let ssh = try await openRunning(.host(saved.openingWith(.ssh)))
        XCTAssertEqual(manager.sessions.count, 3)
        XCTAssertEqual(manager.sessions.map(\.title), ["box", "box", "box"])
        XCTAssertEqual(manager.title(for: .host(saved.openingWith(.ssh))), "box 2")
        XCTAssertEqual(manager.open(.host(saved)), .returned(mosh.id))
        XCTAssertEqual(manager.open(.host(saved.openingWith(.ssh))), .returned(ssh.id))
        XCTAssertEqual(manager.open(.host(saved.openingWith(.rex))), .returned(rex.id))
        XCTAssertEqual(carriers.calls.map { $0.host.carrier }, [.mosh, .rex, .ssh])
        XCTAssertEqual(carriers.calls.map { $0.host.startupCommand }, [saved.startupCommand, nil, nil])
        XCTAssertEqual(manager.sessions.map { $0.session.state }, [.running, .running, .running])
    }

    func testEditingASavedHostCannotSilentlyReturnToAnOldProtocolOrAccount() async throws {
        let first = try await openRunning(.host(box))
        var edited = box
        edited.name = "new name"
        XCTAssertEqual(manager.session(for: .host(edited))?.id, first.id)
        edited.carrier = .rex
        XCTAssertNil(manager.session(for: .host(edited)))
        let second = try await openRunning(.host(edited))
        XCTAssertEqual(manager.session(for: .host(edited))?.id, second.id)
        XCTAssertEqual(first.session.state, .running)
        edited.username = "somebody-else"
        XCTAssertNil(manager.session(for: .host(edited)))
        edited = box
        edited.hostname = "another.example"
        XCTAssertNil(manager.session(for: .host(edited)))
        edited = box
        edited.jumpHostID = UUID()
        XCTAssertNil(manager.session(for: .host(edited)))
    }

    func testCancellingASecondLoginReturnsToTheOriginalTerminal() async throws {
        var host = box
        host.carrier = .rex
        let first = try await openRunning(.host(host))
        guard case .opened(let id) = manager.open(.host(host), newSession: true),
              let second = manager.controller(id) else { return XCTFail() }
        XCTAssertEqual(manager.visibleID, second.id)
        manager.cancelOpening(second)
        XCTAssertEqual(manager.visibleID, first.id)
        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertEqual(first.session.state, .running)
    }

    func testRexPanesFromMoshProfileStartsFreshAndIgnoresDuplicateTaps() async throws {
        var saved = box
        saved.carrier = .mosh
        let mosh = try await openRunning(.host(saved))
        let active = try await openRunning(.host(saved.openingWith(.rex)))
        active.rex.previous = RexPane(sessionID: "session:" + UUID().uuidString, session: "Lab",
                                      window: "Review", id: "block:" + UUID().uuidString,
                                      label: "shell", owner: "phone")
        guard case .opened(let id) = manager.openAnother(from: active),
              let picker = manager.controller(id) else { return XCTFail("Missing fresh picker") }
        XCTAssertEqual(picker.target, active.target)
        XCTAssertNil(picker.rex.previous)
        XCTAssertNil(picker.rex.returnTo)
        XCTAssertEqual(manager.origin(of: picker)?.id, active.id)
        XCTAssertNil(manager.openAnother(from: active))
        XCTAssertEqual(manager.sessions.count, 3)
        manager.cancelOpening(picker)
        XCTAssertEqual(manager.visibleID, active.id)
        XCTAssertEqual(manager.sessions.map(\.id), [mosh.id, active.id])
        XCTAssertEqual(manager.sessions.map { $0.session.state }, [.running, .running])
        XCTAssertEqual(manager.open(.host(saved)), .returned(mosh.id))
    }

    func testRexPanesKeepsQuickConnectAndForgetsOriginAfterAttaching() async throws {
        let target = SessionTarget.quick(box.openingWith(.rex))
        let first = try await openRunning(target)
        guard case .opened(let id) = manager.openAnother(from: first),
              let picker = manager.controller(id) else { return XCTFail("No picker") }
        XCTAssertEqual(picker.target, target)
        XCTAssertEqual(manager.origin(of: picker)?.id, first.id)
        picker.session.terminalResized(size)
        try await waitUntil("second terminal") { picker.session.state == .running }
        XCTAssertNil(manager.origin(of: picker))
        manager.leave()
        XCTAssertNil(manager.openAnother(from: first))
        XCTAssertNil(manager.visibleID)
    }

    func testRexPanesAtCapacityLeavesTheActiveTerminalAlone() async throws {
        let active = try await openRunning(.host(box.openingWith(.rex)))
        for _ in 1..<SessionManager.limit {
            guard case .opened = manager.open(.demo, newSession: true, show: false) else { return XCTFail() }
        }
        XCTAssertEqual(manager.openAnother(from: active), .full)
        XCTAssertEqual(manager.sessions.count, SessionManager.limit)
        XCTAssertEqual(manager.visibleID, active.id)
        XCTAssertEqual(active.session.state, .running)
        XCTAssertFalse(active.terminal.isClosed)
    }

    func testASecondSessionToTheSameHostIsExplicitAndNumbered() async throws {
        let first = try await openRunning(.host(box))
        let second = try await openRunning(.host(box), newSession: true)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.title, "box")
        XCTAssertEqual(second.title, "box 2")
        manager.show(first.id)
        XCTAssertEqual(manager.session(for: .host(box))?.id, first.id, "the one shown last")
        let third = try await openRunning(.host(box), newSession: true)
        XCTAssertEqual(third.title, "box 3")
        manager.end(second.id)
        let fourth = try await openRunning(.host(box), newSession: true)
        XCTAssertEqual(fourth.title, "box 2", "the lowest free number")
        XCTAssertEqual(manager.sessions.map(\.title), ["box", "box 3", "box 2"], "in the order opened")
    }

    func testAResumedSessionIsItsOwnAndCountsForItsHost() async throws {
        var host = box
        host.carrier = .mosh
        let record = SuspendedSession(id: UUID(), host: host, isSavedHost: true, title: "box", suspendedAt: Date(),
                                      reason: .background, autoResume: false, preview: nil,
                                      snapshot: Data("snap".utf8), cols: 40, rows: 12)
        let open = try await openRunning(.host(host))
        let result = manager.open(.resumed(record))
        guard case .opened(let id) = result else { return XCTFail("\(result)") }
        XCTAssertNotEqual(id, open.id, "never merged into the open one")
        XCTAssertEqual(manager.session(for: .host(host))?.target.hostKey, SessionTarget.host(host).hostKey)
        XCTAssertEqual(SessionTarget.resumed(record).hostKey, SessionTarget.host(host).hostKey)
        XCTAssertEqual(SessionTarget.resumed(record).freshLogin, .host(host))
    }

    func testTheCapRefusesANinthButStillReturnsToOpenOnes() async throws {
        var opened: [UUID] = []
        for _ in 0..<SessionManager.limit {
            guard case .opened(let id) = manager.open(.demo, newSession: true, show: false) else { return XCTFail() }
            opened.append(id)
        }
        XCTAssertEqual(manager.open(.host(box)), .full)
        XCTAssertEqual(manager.open(.demo, newSession: true), .full)
        XCTAssertEqual(manager.sessions.count, SessionManager.limit)
        XCTAssertEqual(manager.open(.demo), .returned(opened.last!), "returning needs no room")
        XCTAssertTrue(SessionManager.fullMessage.contains("8"))
        manager.end(opened[0])
        if case .opened = manager.open(.host(box), show: false) {} else { XCTFail("room again") }
    }

    func testEndingClosesTheSessionAndDropsIt() async throws {
        var left: [String] = []
        manager.onLeft = { left.append($0.title) }
        let first = try await openRunning(.host(box))
        let transport = try XCTUnwrap(carriers.transports.first as? CapturingTransport)
        XCTAssertTrue(SessionManager.isLive(first))
        manager.end(first.id)
        XCTAssertNil(manager.visibleID)
        XCTAssertTrue(manager.sessions.isEmpty)
        XCTAssertEqual(first.session.state, .ended(failure: nil))
        XCTAssertTrue(first.terminal.isClosed)
        XCTAssertEqual(left, ["box"], "had run: the save offer's hook")
        withExtendedLifetime(transport) {}

        let confirm = SessionManager.endConfirmation(for: first) {}
        XCTAssertEqual(confirm.title, "End box?")
        XCTAssertTrue(confirm.destructive)
        XCTAssertEqual(confirm.detail, ["me@box.example"])
    }

    func testSwitchingOrderAndNeighboursWithoutWrapping() async throws {
        let a = try await openRunning(.host(box))
        let b = try await openRunning(.host(nas))
        let c = try await openRunning(.demo)
        XCTAssertEqual(manager.visibleID, c.id)
        manager.showNeighbour(forward: true)
        XCTAssertEqual(manager.visibleID, c.id, "no wrap at the end")
        manager.showNeighbour(forward: false)
        XCTAssertEqual(manager.visibleID, b.id)
        XCTAssertFalse(manager.switchedForward)
        manager.showNeighbour(forward: false)
        XCTAssertEqual(manager.visibleID, a.id)
        manager.showNeighbour(forward: false)
        XCTAssertEqual(manager.visibleID, a.id, "no wrap at the start")
        manager.show(c.id)
        XCTAssertTrue(manager.switchedForward)

        let summaries = manager.summaries
        XCTAssertEqual(summaries.map(\.title), ["box", "nas", "demo"])
        XCTAssertEqual(summaries.map(\.isOnScreen), [false, false, true])
        XCTAssertEqual(summaries.map(\.status), ["Live", "Live", "Live"])
        XCTAssertEqual(summaries.map(\.carrier), ["ssh", "ssh", "demo"])
        XCTAssertEqual(summaries[0].health, .live)
        manager.leave()
        XCTAssertEqual(manager.lastVisibleID, c.id)
        XCTAssertTrue(manager.summaries.allSatisfy { !$0.isOnScreen })
    }

    func testOpeningAHostWhoseSessionEndedLogsInAgainInPlace() async throws {
        let first = try await openRunning(.host(box))
        let transport = try XCTUnwrap(carriers.transports.first as? CapturingTransport)
        await transport.close()
        try await waitUntil("ended") { first.session.state == .ended(failure: nil) }
        manager.leave()
        XCTAssertEqual(manager.open(.host(box)), .returned(first.id))
        try await waitUntil("running again") { first.session.state == .running }
        XCTAssertEqual(carriers.calls.count, 2)
    }

    // MARK: Off-screen questions and attention

    func testASignInQuestionForAHiddenSessionWaitsAndMarksIt() async throws {
        credentials = InMemoryCredentials()
        manager = makeManager(coordinator: coordinator)
        let shown = try await openRunning(.demo)
        // Opened out of sight: it is laid out off screen, connects, and asks for a password.
        guard case .opened(let id) = manager.open(.host(box), show: false) else { return XCTFail() }
        let hidden = try XCTUnwrap(manager.controller(id))
        try await waitUntil("asked") { hidden.credentialPrompter.request != nil }
        XCTAssertEqual(manager.visibleID, shown.id, "not pulled on screen")
        XCTAssertEqual(hidden.attention, .signIn)
        XCTAssertEqual(manager.summary(hidden).status, "Needs you: sign in")
        XCTAssertEqual(manager.attentionCount(excluding: shown.id), 1, "the chip's badge")
        XCTAssertEqual(manager.attentionCount(excluding: hidden.id), 0)

        manager.show(hidden.id)
        XCTAssertNil(hidden.attention, "on screen: the card itself shows")
        XCTAssertNotNil(hidden.credentialPrompter.request, "still waiting, surfaced now")
        hidden.credentialPrompter.answer(CredentialAnswer(secret: "typed", save: false))
        try await waitUntil("running") { hidden.session.state == .running }
        XCTAssertEqual(hidden.typedSecret, "typed")
    }

    func testAHostKeyQuestionOffScreenOutranksTheBellAndGoesWhenAnswered() async throws {
        carriers.hostKey = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:test")
        let shown = try await openRunning(.demo)
        guard case .opened(let id) = manager.open(.host(nas), show: false) else { return XCTFail() }
        let hidden = try XCTUnwrap(manager.controller(id))
        try await waitUntil("asked") { hidden.hostKeyPrompter.request != nil }
        XCTAssertEqual(hidden.attention, .hostKey)
        let view = try XCTUnwrap(hidden.terminal.builtView)
        hidden.terminal.coordinator.bell(source: view)
        XCTAssertEqual(hidden.attention, .hostKey, "a question outranks the bell")
        hidden.hostKeyPrompter.answer(true)
        try await waitUntil("running") { hidden.session.state == .running }
        XCTAssertNil(hidden.attention)
        hidden.terminal.coordinator.bell(source: view)
        XCTAssertEqual(hidden.attention, .bell)
        XCTAssertEqual(manager.summary(hidden).status, "Live · bell rang")
        shown.terminal.coordinator.onBell?()
        XCTAssertNil(shown.attention, "on screen the bell is only a bell")
    }

    func testAHiddenSessionThatEndsIsMarked() async throws {
        let first = try await openRunning(.host(box))
        _ = try await openRunning(.host(nas))
        XCTAssertNil(first.attention)
        let transport = try XCTUnwrap(carriers.transports.first as? CapturingTransport)
        await transport.close()
        try await waitUntil("ended") { first.attention == .ended }
        XCTAssertEqual(manager.summary(first).status, "Ended")
        XCTAssertFalse(manager.summary(first).isLive)
        manager.show(first.id)
        XCTAssertNil(first.attention)
    }

    // MARK: Background

    func testRexBackgroundAndDetachLeaveTheRemoteShellRunning() async throws {
        var host = box
        host.carrier = .rex
        let session = try await openRunning(.host(host))
        XCTAssertTrue(manager.needsBackgroundGrace)
        XCTAssertEqual(session.target.carrierLabel, "rex")
        let dialog = SessionManager.endConfirmation(for: session) {}
        XCTAssertEqual(dialog.confirmTitle, "Detach")
        XCTAssertFalse(dialog.destructive)
        manager.backgroundGraceEnded()
        XCTAssertEqual(session.session.state, .ended(failure: nil))
        XCTAssertNotNil(session.closedInBackground)
        session.reconnect()
        try await waitUntil { session.session.state == .running }
        XCTAssertEqual(carriers.calls.map { $0.host.carrier }, [.rex, .rex])
        manager.end(session.id)
    }

    func testCancelledRexPickerDismissesAndDoesNotConsumeNextChoice() async throws {
        let picker = RexPrompter()
        let browser = RexBrowser(sessions: [], reload: { [] }, preview: { _ in "" })
        let task = Task { try await picker.choose(browser) }
        try await waitUntil { picker.request != nil }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled picker returned a pane") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(picker.request)
        let second = Task { try await picker.choose(browser) }
        try await waitUntil { picker.request != nil }
        picker.answer(.create("dev"))
        guard case .create("dev") = try await second.value else { return XCTFail("Lost selection") }
    }

    func testBackgroundGraceEndingClosesSSHHonestlyAndReconnectReusesTheTypedSecret() async throws {
        credentials = InMemoryCredentials()
        manager = makeManager(coordinator: coordinator)
        var asked = 0
        guard case .opened(let id) = manager.open(.host(box)) else { return XCTFail() }
        let ssh = try XCTUnwrap(manager.controller(id))
        ssh.session.terminalResized(size)
        try await waitUntil("asked") { ssh.credentialPrompter.request != nil }
        asked += 1
        ssh.credentialPrompter.answer(CredentialAnswer(secret: "s3cret", save: false))
        try await waitUntil("running") { ssh.session.state == .running }
        let demo = try await openRunning(.demo)
        XCTAssertTrue(manager.needsBackgroundGrace)

        manager.backgroundGraceEnded()
        XCTAssertEqual(ssh.session.state, .ended(failure: nil), "not left looking alive")
        XCTAssertNotNil(ssh.closedInBackground)
        XCTAssertEqual(manager.summary(ssh).status, "Closed in the background")
        XCTAssertEqual(ssh.attention, .ended, "off screen: marked")
        XCTAssertEqual(demo.session.state, .running, "only SSH can't live through a suspension")
        XCTAssertFalse(manager.needsBackgroundGrace)
        XCTAssertEqual(ssh.typedSecret, "s3cret", "kept in memory for Reconnect")
        XCTAssertEqual(EndedNote.closedInBackground.title, "Closed in the background")

        // Back to it from its host card: one tap logs in again, no question asked.
        XCTAssertEqual(manager.open(.host(box)), .returned(ssh.id))
        try await waitUntil("running again") { ssh.session.state == .running }
        XCTAssertNil(ssh.closedInBackground)
        XCTAssertNil(ssh.credentialPrompter.request)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(carriers.calls.count, 2)
        if case .password(let secret)? = carriers.calls.last?.credential {
            XCTAssertEqual(secret, "s3cret")
        } else {
            XCTFail("signed in with the typed password")
        }
        XCTAssertEqual(carriers.calls.last?.host.startupCommand, "tmux new -A -s main", "the startup command runs again")
    }

    func testTheGraceLeavesMoshAndEndedSessionsAlone() async throws {
        var host = box
        host.carrier = .mosh
        carriers.make = { _ in FakeResumableTransport() }
        let mosh = try await openRunning(.host(host))
        XCTAssertFalse(manager.needsBackgroundGrace, "mosh is suspended instead")
        manager.backgroundGraceEnded()
        XCTAssertEqual(mosh.session.state, .running)
        XCTAssertNil(mosh.closedInBackground)
    }

    // MARK: Per-session Files and snippets

    func testFilesAndSnippetsGoToTheirOwnSession() async throws {
        credentials = InMemoryCredentials()
        manager = makeManager(coordinator: coordinator)
        var controllers: [SessionController] = []
        for (host, secret) in [(box, "one"), (nas, "two")] {
            guard case .opened(let id) = manager.open(.host(host), show: false) else { return XCTFail() }
            let controller = try XCTUnwrap(manager.controller(id))
            try await waitUntil("asked") { controller.credentialPrompter.request != nil }
            controller.credentialPrompter.answer(CredentialAnswer(secret: secret, save: false))
            try await waitUntil("running") { controller.session.state == .running }
            controllers.append(controller)
        }
        let (a, b) = (controllers[0], controllers[1])
        // Each terminal's own OSC 7 report.
        a.terminal.coordinator.feed(Data("\u{1b}]7;file://box.example/srv/a\u{7}".utf8))
        b.terminal.coordinator.feed(Data("\u{1b}]7;file://nas.example/home/b\u{7}".utf8))
        try await waitUntil("reported") { a.controls.workingDirectory != nil && b.controls.workingDirectory != nil }
        let filesA = a.filesPanel(), filesB = b.filesPanel()
        XCTAssertEqual(filesA.target, .host(box))
        XCTAssertEqual(filesB.target, .host(nas))
        XCTAssertEqual(filesA.handoff.typedSecret, "one")
        XCTAssertEqual(filesB.handoff.typedSecret, "two")
        XCTAssertEqual(filesA.handoff.startPath, "/srv/a")
        XCTAssertEqual(filesB.handoff.startPath, "/home/b")

        b.controls.send(Snippet(name: "st", body: "git status"))
        let sent = carriers.transports.compactMap { $0 as? CapturingTransport }
        XCTAssertEqual(sent.count, 2)
        try await waitUntil("sent") { !sent[1].sent.isEmpty }
        XCTAssertEqual(sent[1].sent, Array("git status\r".utf8))
        XCTAssertTrue(sent[0].sent.isEmpty, "not the other session")
    }

    func testThePreviewIsTheScreenUpToTheCursor() {
        XCTAssertEqual(TerminalHost.tail(["", "$ ls", "a b", "$ ", "", ""], cursorRow: 3, count: 3), ["$ ls", "a b", "$ "])
        XCTAssertEqual(TerminalHost.tail(["", "", "$ "], cursorRow: 2, count: 3), ["$ "], "no blank lines leading")
        XCTAssertEqual(TerminalHost.tail(["x", "", "", "y"], cursorRow: 0, count: 2), ["y"], "text below the cursor counts")
        XCTAssertEqual(TerminalHost.tail([], cursorRow: 0, count: 3), [])
    }

    // MARK: Several mosh sessions across a kill

    func testSeveralMoshSessionsSuspendTogetherAndComeBackInOrderAfterAKill() async throws {
        var host = box, other = nas
        host.carrier = .mosh
        other.carrier = .mosh
        carriers.make = { _ in FakeResumableTransport() }
        let first = try await openRunning(.host(host))
        let second = try await openRunning(.host(other))
        let ssh = try await openRunning(.demo)
        manager.show(first.id)

        await coordinator.enteredBackground()
        XCTAssertEqual(first.session.state, .suspended)
        XCTAssertEqual(second.session.state, .suspended)
        XCTAssertEqual(ssh.session.state, .running)
        let transports = carriers.transports.compactMap { $0 as? FakeResumableTransport }
        let stored = transports.compactMap { storage.files[$0.sessionID] }
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored.map(\.order), [0, 1])
        XCTAssertEqual(stored.map(\.wasOnScreen), [true, false])
        XCTAssertEqual(stored.map(\.title), ["box", "nas"])

        // iOS ends the app. The next launch: a new coordinator and manager, same storage.
        let relaunched = ResumeCoordinator(storage: storage, engine: engine, contactTimeout: 7)
        let next = makeManager(coordinator: relaunched)
        let reopen = relaunched.sessionsToReopenAtLaunch()
        XCTAssertEqual(reopen.records.map(\.title), ["box", "nas"], "in the order they were open")
        XCTAssertEqual(reopen.show, transports[0].sessionID, "the one on screen")
        engine.queue(.transport(FakeResumableTransport(sessionID: transports[0].sessionID, output: "restored box")))
        engine.queue(.transport(FakeResumableTransport(sessionID: transports[1].sessionID, output: "restored nas")))
        next.restore(reopen.records, showing: reopen.show)
        XCTAssertEqual(next.sessions.map(\.title), ["box", "nas"])
        let shown = try XCTUnwrap(next.visible)
        XCTAssertEqual(shown.title, "box")
        XCTAssertEqual(shown.session.state, .resuming)
        shown.session.terminalResized(size)   // the screen lays it out
        await relaunched.settle()
        XCTAssertEqual(next.sessions.map(\.session.state), [.running, .running], "the hidden one too, at its off-screen size")
        XCTAssertTrue(relaunched.parked.isEmpty, "both open again, none left on the hosts screen")
        XCTAssertNotNil(next.placement(of: next.sessions[1].session))
        XCTAssertEqual(next.placement(of: next.sessions[0].session), SessionPlacement(order: 0, onScreen: true))
        withExtendedLifetime(ssh) {}
    }

    func testRestoreWithTheHostsScreenUpShowsNoneAndOldRecordsShowTheNewest() throws {
        func record(_ title: String, ago: TimeInterval, order: Int?, onScreen: Bool?) -> SuspendedSession {
            SuspendedSession(id: UUID(), host: box, isSavedHost: true, title: title,
                             suspendedAt: Date(timeIntervalSinceNow: -ago), reason: .background, autoResume: true,
                             preview: nil, snapshot: Data(), cols: 40, rows: 12, order: order, wasOnScreen: onScreen)
        }
        let a = record("a", ago: 10, order: 1, onScreen: false), b = record("b", ago: 10, order: 0, onScreen: false)
        try storage.save(a)
        try storage.save(b)
        let reopen = ResumeCoordinator(storage: storage, engine: engine).sessionsToReopenAtLaunch()
        XCTAssertEqual(reopen.records.map(\.title), ["b", "a"])
        XCTAssertNil(reopen.show, "the hosts screen was up: it stays up")

        let legacy = MemoryResumeStorage()
        let old = record("old", ago: 600, order: nil, onScreen: nil), new = record("new", ago: 60, order: nil, onScreen: nil)
        try legacy.save(old)
        try legacy.save(new)
        let fromOld = ResumeCoordinator(storage: legacy, engine: engine).sessionsToReopenAtLaunch()
        XCTAssertEqual(fromOld.records.map(\.title), ["new", "old"])
        XCTAssertEqual(fromOld.show, new.id, "records from one-session days: the newest, as before")

        // Records written before placement existed still decode.
        let json = try JSONEncoder().encode(old)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        object.removeValue(forKey: "order")
        object.removeValue(forKey: "wasOnScreen")
        let decoded = try JSONDecoder().decode(SuspendedSession.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.order)
        XCTAssertEqual(decoded.id, old.id)
    }
}
