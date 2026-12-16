import ClackSFTP
import ClackTransport
import XCTest
@testable import Clack

/// Files opened from a live session: what it connects to, when the key shows, where
/// it starts, and that it doesn't ask again for what the session already settled.
@MainActor
final class SessionFilesTests: XCTestCase {
    private let rejected = TransportError.authFailed("Permission denied: the server rejected the password for u.")

    private func knownHosts() -> KnownHostsStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-session-files-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return KnownHostsStore(directory: dir)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private let presented = HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:session-files-test")

    // MARK: Target and visibility

    func testEverySessionKindHasAFilesTargetMoshUsesTheHostsSSHSettings() {
        let saved = HostProfile(name: "box", hostname: "box.example.net", port: 2222, username: "u", auth: .password, carrier: .mosh)
        let quick = HostProfile(name: "", hostname: "q.example.net", username: "u", auth: .password)
        XCTAssertEqual(SessionFiles.target(for: .host(saved)), .host(saved))
        XCTAssertEqual(SessionFiles.target(for: .quick(quick)), .host(quick))
        XCTAssertEqual(SessionFiles.target(for: .demo), .demo)
        let record = SuspendedSession(id: UUID(), host: saved, isSavedHost: true, title: "box", suspendedAt: Date(),
                                      reason: .background, autoResume: true,
                                      preview: ScreenPreview(rows: [Data("x".utf8)], cursorRow: 0, cursorCol: 1),
                                      snapshot: Data([1]), cols: 80, rows: 24)
        XCTAssertEqual(SessionFiles.target(for: .resumed(record)), .host(saved))
        // The endpoint Files shows (and signs in to) is the SSH one, port included.
        XCTAssertEqual(SessionFiles.target(for: .host(saved)).endpoint, "u@box.example.net:2222")
    }

    func testTheFilesKeyShowsOnlyWhileRunning() {
        XCTAssertTrue(SessionFiles.isOffered(state: .running))
        for state: TerminalSession.State in [.idle, .connecting, .suspended, .resuming,
                                             .ended(failure: nil), .ended(failure: "gone")] {
            XCTAssertFalse(SessionFiles.isOffered(state: state), "\(state)")
        }
    }

    // MARK: Handoff

    func testHandoffCarriesTheTypedSecretAndWhetherTheHostIsSaved() {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password)
        let saved = SessionFiles.handoff(for: .host(host), typedSecret: "typed", workingDirectory: "file://box/srv/www")
        XCTAssertEqual(saved, FilesHandoff(canSaveSecrets: true, typedSecret: "typed", startPath: "/srv/www"))
        let quick = SessionFiles.handoff(for: .quick(host), typedSecret: "typed", workingDirectory: nil)
        XCTAssertEqual(quick, FilesHandoff(canSaveSecrets: false, typedSecret: "typed", startPath: nil))
        let demo = SessionFiles.handoff(for: .demo, typedSecret: "demo", workingDirectory: nil)
        XCTAssertNil(demo.typedSecret, "the demo tree has no sign-in")
        XCTAssertFalse(demo.canSaveSecrets)
    }

    func testTheSessionConnectorKeepsTheTypedSecretForFilesAndForgetsIt() async throws {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password)
        let connector = HostConnector(
            credentials: InMemoryCredentials(), knownHosts: knownHosts(),
            carriers: CarrierConnectors(ssh: { _, _, _, _, _ in ScriptedTransport(label: "ssh") },
                                        mosh: { _, _, _, _, _ in ScriptedTransport(label: "mosh") }),
            canSaveSecrets: true, askHostKey: { _ in true },
            askSecret: { _ in CredentialAnswer(secret: "typed", save: false) })
        XCTAssertNil(connector.typedSecret)
        _ = try await connector.connect(host, size: TerminalSize(cols: 80, rows: 24))
        XCTAssertEqual(connector.typedSecret, "typed")
        connector.forgetTypedSecret()
        XCTAssertNil(connector.typedSecret)
        connector.reuseTypedSecret("")
        XCTAssertNil(connector.typedSecret, "an empty secret is not one")
    }

    // MARK: Start folder

    func testStartFolderFromTheTerminalsOSC7Report() {
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "file://box/home/u/src"), "/home/u/src")
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "file:///var/log/"), "/var/log")
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "file://box/home/u/My%20Files"), "/home/u/My Files")
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "file://box/"), "/")
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "kitty-shell-cwd://box/opt/app"), "/opt/app")
        XCTAssertEqual(SessionFiles.startPath(fromReportedDirectory: "/home/u//"), "/home/u")
        // Nothing reported, or nothing usable: the remote home.
        XCTAssertNil(SessionFiles.startPath(fromReportedDirectory: nil))
        XCTAssertNil(SessionFiles.startPath(fromReportedDirectory: "  "))
        XCTAssertNil(SessionFiles.startPath(fromReportedDirectory: "file://box"))
        XCTAssertNil(SessionFiles.startPath(fromReportedDirectory: "https://example.com/home/u"))
        XCTAssertNil(SessionFiles.startPath(fromReportedDirectory: "home/u"))
    }

    func testLiveFolderOverridesAnOldReportWithFallbackWhenUnavailable() async {
        let current = FileBrowserModel(connect: { DemoFileSystem.sample() }, startPath: "/stale")
        await current.start(locate: { "/home/demo/projects" })
        XCTAssertEqual(current.path, "/home/demo/projects")
        XCTAssertNil(current.notice)
        await current.close()

        let fallback = FileBrowserModel(connect: { DemoFileSystem.sample() }, startPath: "/home/demo/projects")
        await fallback.start(locate: { nil })
        XCTAssertEqual(fallback.path, "/home/demo/projects")
        XCTAssertNil(fallback.notice)
        await fallback.close()
    }

    func testTheBrowserStartsInTheStartFolderThenFallsBackToHomeWithANotice() async {
        let good = FileBrowserModel(connect: { DemoFileSystem.sample() }, startPath: "/home/demo/projects")
        await good.start()
        XCTAssertEqual(good.path, "/home/demo/projects")
        XCTAssertNil(good.notice)
        await good.close()

        let missing = FileBrowserModel(connect: { DemoFileSystem.sample() }, startPath: "/srv/nope")
        await missing.start()
        XCTAssertEqual(missing.phase, .ready)
        XCTAssertEqual(missing.path, "/home/demo")
        XCTAssertEqual(missing.notice?.text, "Couldn't open the terminal's folder \u{201C}/srv/nope\u{201D}. This is your home folder.")
        // The start folder is a one-off: a reconnect comes back to where you are.
        await missing.navigate(to: "/home/demo/backups")
        await missing.reconnect()
        XCTAssertEqual(missing.path, "/home/demo/backups")
        await missing.close()
    }

    // MARK: No second prompt

    func testFilesFromASessionReuseTheTypedPasswordAndTheTrustedKeyWithoutAsking() async throws {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password, carrier: .mosh)
        let store = knownHosts()
        // The session's sign-in trusted the key and remembered it.
        try store.trust(presented, hostname: host.hostname, port: host.port)
        let credentials = InMemoryCredentials()
        let seen = OpenLog()
        let controller = FileBrowserController(
            target: .host(host),
            handoff: FilesHandoff(canSaveSecrets: true, typedSecret: "typed", startPath: "/home/demo/projects"),
            open: { [presented] profile, credential, known, validate in
                seen.record(profile, credential)
                guard await validate(presented, known) else { throw TransportError.hostKeyRejected }
                guard case .password("typed") = credential else { throw TransportError.authFailed("wrong") }
                return DemoFileSystem.sample()
            }, credentials: credentials, knownHosts: store)

        await controller.model.start()
        XCTAssertNil(controller.hostKeyPrompter.request)
        XCTAssertNil(controller.credentialPrompter.request)
        XCTAssertEqual(controller.model.phase, .ready)
        XCTAssertEqual(controller.model.path, "/home/demo/projects")
        XCTAssertEqual(seen.count, 1)
        let saved = try await credentials.password(hostID: host.id)
        XCTAssertNil(saved, "a reused secret is never written to the Keychain")
        await controller.close()
    }

    func testAReusedSecretThatIsRejectedAsksAsUsual() async throws {
        let host = HostProfile(name: "", hostname: "q.example.net", username: "u", auth: .password)
        let store = knownHosts()
        try store.trust(presented, hostname: host.hostname, port: host.port)
        let rejected = self.rejected
        let controller = FileBrowserController(
            target: .host(host),
            handoff: FilesHandoff(canSaveSecrets: false, typedSecret: "stale", startPath: nil),
            open: { [presented] _, credential, known, validate in
                guard await validate(presented, known) else { throw TransportError.hostKeyRejected }
                guard case .password("new") = credential else { throw rejected }
                return DemoFileSystem.sample()
            }, credentials: InMemoryCredentials(), knownHosts: store)

        let starting = Task { await controller.model.start() }
        try await waitUntil { controller.credentialPrompter.request != nil }
        XCTAssertNotNil(controller.credentialPrompter.request?.failure)
        XCTAssertEqual(controller.credentialPrompter.request?.canSave, false, "a quick-connect host has nothing to save to")
        XCTAssertNil(controller.hostKeyPrompter.request)
        controller.credentialPrompter.answer(CredentialAnswer(secret: "new", save: false))
        await starting.value
        XCTAssertEqual(controller.model.phase, .ready)
        await controller.close()
    }

    func testFromTheHostsListNothingIsHandedOverAndSavingIsOffered() async throws {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password)
        let store = knownHosts()
        try store.trust(presented, hostname: host.hostname, port: host.port)
        let controller = FileBrowserController(
            target: .host(host),
            open: { [presented] _, credential, known, validate in
                guard await validate(presented, known) else { throw TransportError.hostKeyRejected }
                guard case .password("pw") = credential else { throw TransportError.authFailed("wrong") }
                return DemoFileSystem.sample()
            }, credentials: InMemoryCredentials(), knownHosts: store)
        let starting = Task { await controller.model.start() }
        try await waitUntil { controller.credentialPrompter.request != nil }
        XCTAssertEqual(controller.credentialPrompter.request?.canSave, true)
        XCTAssertNil(controller.credentialPrompter.request?.failure)
        controller.credentialPrompter.answer(CredentialAnswer(secret: "pw", save: false))
        await starting.value
        XCTAssertEqual(controller.model.path, "/home/demo")
        await controller.close()
    }

    func testTheDemoSessionOpensTheDemoTree() async {
        let controller = FileBrowserController(target: SessionFiles.target(for: .demo),
                                               handoff: SessionFiles.handoff(for: .demo, typedSecret: nil, workingDirectory: nil))
        await controller.model.start()
        XCTAssertEqual(controller.model.phase, .ready)
        XCTAssertEqual(controller.model.path, "/home/demo")
        await controller.close()
    }
}
