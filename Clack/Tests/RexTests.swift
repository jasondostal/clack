import ClackTransport
import XCTest
@testable import Clack
@testable import ClackRex

@MainActor
final class RexTests: XCTestCase {
    private let sessionID = "session:" + UUID().uuidString
    private let blockID = "block:" + UUID().uuidString

    private func pane(sessionID: String? = nil, id: String? = nil, name: String = "shell",
                      window: String = "Editor", owner: String? = nil) -> RexPane {
        RexPane(sessionID: sessionID ?? self.sessionID, session: "demo-project", window: window,
                id: id ?? blockID, label: name, owner: owner, process: "bash", folder: "private-dir")
    }

    private func directory(_ panes: [RexPane]) -> RexBrowser {
        let sessions = [RexSession(id: sessionID, name: "demo-project", panes: panes)]
        return RexBrowser(sessions: sessions, reload: { sessions }, preview: { _ in "" })
    }

    func testOnlyAnUnavailableRexHandshakeOffersAShell() async throws {
        for error: Error in [RexUnavailable(), TransportError.hostKeyRejected, TransportError.authFailed("denied"),
                             TransportError.connectFailed("SSH connected.")] {
            let session = TerminalSession(title: "test") { _ in throw error }
            session.terminalResized(TerminalSize(cols: 80, rows: 24))
            for _ in 0..<100 {
                if case .ended = session.state { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard case .ended(let reason) = session.state else { return XCTFail("No error") }
            XCTAssertEqual(session.rexUnavailable, error is RexUnavailable)
            if error is RexUnavailable {
                XCTAssertTrue(reason?.contains("rex server start") == true)
                session.reconnect()
                XCTAssertFalse(session.rexUnavailable)
            }
            session.disconnect()
        }
    }

    func testDisplayNamesSearchAndProgress() {
        let defaultLabel = pane()
        XCTAssertEqual(defaultLabel.paneTitle, "Editor")
        XCTAssertEqual(defaultLabel.nameForEditing, "")
        XCTAssertEqual(defaultLabel.subtitle, "bash · private-dir")
        XCTAssertEqual(defaultLabel.chipTitle(host: "server"), "server · Editor")
        XCTAssertEqual(defaultLabel.chipDetail(host: "server"), "Editor")
        XCTAssertEqual(defaultLabel.chipDetail(host: "Editor"), "demo-project")
        XCTAssertEqual(defaultLabel.breadcrumb, "demo-project › Editor")
        let generic = pane(window: "Shell")
        XCTAssertEqual(generic.paneTitle, "bash")
        XCTAssertEqual(generic.chipTitle(host: "server"), "server · demo-project")
        XCTAssertNil(generic.chipDetail(host: "Demo-Project"))
        XCTAssertEqual(generic.breadcrumb, "demo-project")
        var logs = pane(name: "logs")
        XCTAssertEqual(logs.paneTitle, "logs")
        XCTAssertEqual(logs.nameForEditing, "logs")
        XCTAssertEqual(logs.subtitle, "Editor · bash · private-dir")
        XCTAssertEqual(logs.chipTitle(host: "server"), "server · logs")
        XCTAssertEqual(logs.breadcrumb, "demo-project › Editor › logs")
        XCTAssertEqual(logs.switcherTitle, "logs")
        XCTAssertEqual(logs.switcherContext(host: "server"), "server › demo-project › Editor")
        XCTAssertEqual(generic.switcherTitle, "demo-project")
        XCTAssertEqual(generic.switcherContext(host: "server"), "server")
        logs.status = RexProgramStatus(state: .working, title: "Swift", progress: 42)
        XCTAssertEqual(logs.status?.caption, "Working · 42% · Swift")
        for phrase in ["editor", "LOGS", "BASH", "priv", "Swift", "project", "working", String(logs.id.suffix(6))] {
            XCTAssertTrue(logs.matches(phrase), phrase)
        }
        XCTAssertFalse(logs.matches("other"))
    }

    func testReportsDistinguishWhatIsWaitingWithoutQuotingProgramsInTheSwitcher() {
        let labels: [(RexProgramStatus.Kind?, String)] = [
            (.question, "Has a question"), (.auth, "Needs sign-in"), (.permission, "Needs approval"), (nil, "Needs input")
        ]
        for (kind, label) in labels {
            var waiting = pane()
            let report = RexProgramStatus(state: .blocked, title: "Review", progress: nil, kind: kind)
            waiting.status = report
            XCTAssertEqual(report.summary, label)
            XCTAssertEqual(report.caption, label + " · Review")
            XCTAssertTrue(waiting.matches(label))
            XCTAssertTrue(waiting.matches("Review"))
        }
        XCTAssertTrue(SessionAttention.rexProgram.isQuestion)
        XCTAssertNotEqual(SessionAttention.rexProgram.symbol, SessionAttention.agentSign.symbol)
    }

    func testWaitingFilterUsesOnlyBlockedReportsAndRespectsSearchAndOrder() {
        var compile = pane(name: "Build")
        compile.status = RexProgramStatus(state: .working, title: "Waiting", progress: 63)
        var review = pane(id: "block:2", name: "Review")
        review.status = RexProgramStatus(state: .blocked, title: "Tests", progress: nil, kind: .permission)
        var prompt = pane(id: "block:3", name: "Dev")
        prompt.status = RexProgramStatus(state: .blocked, title: nil, progress: nil)
        let list = [RexSession(id: sessionID, name: "Project", panes: [compile, review, prompt]),
                    RexSession(id: "session:empty", name: "Archive", panes: [])]
        for query in ["", "project"] {
            let result = RexDirectory(list, query: query, waitingOnly: true)
            XCTAssertEqual(result.groups.first?.panes, [review, prompt])
            XCTAssertTrue(result.other.isEmpty)
        }
        XCTAssertEqual(RexDirectory(list, query: "approval", waitingOnly: true).groups.first?.panes, [review])
        XCTAssertTrue(RexDirectory(list, query: "build", waitingOnly: true).groups.isEmpty)
        XCTAssertEqual(RexDirectory(list, query: "").groups.first?.panes.count, 3)
    }

    func testDirectorySurfacesLivePanesAndKeepsEmptySessionsSearchable() {
        let empty = RexSession(id: "session:empty", name: "History", panes: [])
        let other = RexSession(id: "session:other", name: "demo-project", panes: [])
        let active = RexSession(id: sessionID, name: "demo-project", panes: [
            pane(name: "Build"), pane(id: "block:2", name: "Review")
        ])
        let list = [empty, active, other]
        let all = RexDirectory(list, query: "")
        XCTAssertEqual(all.groups.map(\.id), [active.id])
        XCTAssertEqual(all.other.map(\.name), ["History", "demo-project"])
        XCTAssertFalse(all.needsID(empty))
        XCTAssertTrue(all.needsID(active))
        XCTAssertTrue(all.needsID(other))
        let specific = RexDirectory(list, query: "review")
        XCTAssertEqual(specific.groups.first?.panes.map(\.label), ["Review"])
        XCTAssertTrue(specific.other.isEmpty)
        XCTAssertTrue(specific.needsID(active))
        XCTAssertEqual(RexDirectory(list, query: "PROJECT").groups.first?.panes.count, 2)
        XCTAssertEqual(RexDirectory(list, query: "hist").other, [empty])
        XCTAssertTrue(RexDirectory(list, query: "missing").groups.isEmpty)
    }

    func testActivityStoresOnlyIDsSurvivesOtherProtocolsAndClearsOnForgetOrPrune() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let activity = HostActivityStore(directory: dir)
        let a = UUID(), b = UUID(), c = UUID()
        let selected = pane(owner: "private-client")
        let location = try XCTUnwrap(RexLocation(selected))
        XCTAssertNil(RexLocation(pane(id: "block:untrusted-text")))
        for id in [a, b, c] { activity.markConnected(id, rexPane: selected) }
        let data = try String(contentsOf: dir.appendingPathComponent("host-activity.json"), encoding: .utf8)
        for value in ["demo-project", "private-client", "private-dir", "Editor", "bash"] {
            XCTAssertFalse(data.contains(value))
        }
        let restored = HostActivityStore(directory: dir)
        XCTAssertEqual(restored.lastRexPane[a], location)
        restored.forget(a)
        restored.prune(keeping: [b])
        let pruned = HostActivityStore(directory: dir)
        XCTAssertEqual(pruned.lastRexPane, [b: location])
        pruned.markConnected(b)
        XCTAssertEqual(HostActivityStore(directory: dir).lastRexPane[b], location)
        pruned.forget(b)
        XCTAssertTrue(HostActivityStore(directory: dir).lastRexPane.isEmpty)
    }

    func testSwitchingPanesUpdatesReturnWithoutChangingTheLoginTime() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let activity = HostActivityStore(directory: dir)
        let id = UUID(), first = pane(), second = pane(id: "block:" + UUID().uuidString)
        let loginTime = Date(timeIntervalSince1970: 1_777_000_000)
        activity.markConnected(id, at: loginTime, rexPane: second)
        activity.markViewed(first, on: id)
        let cold = HostActivityStore(directory: dir)
        XCTAssertEqual(cold.lastRexPane[id], RexLocation(first))
        XCTAssertEqual(cold.lastConnected(id), loginTime)
        cold.forget(id)
        cold.markViewed(second, on: id)
        XCTAssertTrue(HostActivityStore(directory: dir).lastRexPane.isEmpty)
    }

    func testExplicitReturnMatchesBothIDsAndUsesFreshMetadata() async throws {
        let prompter = RexPrompter()
        prompter.returnTo = try XCTUnwrap(RexLocation(pane()))
        let renamed = pane(name: "renamed")
        let result = try await prompter.choose(directory([pane(name: "shell", owner: "other"), renamed]))
        guard case .attach(let selected) = result else { return XCTFail("Missing pane") }
        XCTAssertEqual(selected, renamed)
    }

    func testInterruptedDraftOnlyRecoversForTheSameUnoccupiedPane() async throws {
        let original = pane()
        let prompter = RexPrompter()
        prompter.previous = original
        let line = "printf 'unsent'"
        for occupiedOrGone in [[pane(owner: "other")], [pane(id: "block:" + UUID().uuidString)], []] {
            prompter.keepForRetry(line)
            do {
                _ = try await prompter.choose(directory(occupiedOrGone))
                XCTFail("An interrupted draft may only retry the same free pane")
            } catch {
                XCTAssertNil(prompter.request)
                let restored = try XCTUnwrap(prompter.recoverDraft(for: original))
                XCTAssertEqual(restored.text, line)
                XCTAssertTrue(restored.recovered)
                XCTAssertNil(prompter.recoverDraft(for: original))
            }
        }
        prompter.keepForRetry(line)
        let renamed = pane(name: "new name")
        guard case .attach(let selected) = try await prompter.choose(directory([renamed])) else {
            return XCTFail("Missing pane")
        }
        XCTAssertEqual(prompter.recoverDraft(for: selected)?.text, line)
        prompter.keepForRetry(line)
        XCTAssertNil(prompter.recoverDraft(for: pane(sessionID: "session:" + UUID().uuidString)))
    }

    func testPickerFollowsProgramChangesAndDropsThemOnDismissal() async throws {
        let prompter = RexPrompter()
        var browser = directory([pane()])
        let (stream, updates) = AsyncStream<[RexSession]>.makeStream()
        browser.updates = stream
        let request = Task { try await prompter.choose(browser) }
        for _ in 0..<100 where prompter.request == nil { try await Task.sleep(for: .milliseconds(5)) }
        var waiting = pane()
        waiting.status = RexProgramStatus(state: .blocked, title: "Review", progress: nil, kind: .question)
        updates.yield(directory([waiting]).sessions)
        for _ in 0..<100 where prompter.listing == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(prompter.listing?.first?.panes, [waiting])
        prompter.answer(.attach(waiting))
        XCTAssertNil(prompter.request)
        XCTAssertNil(prompter.listing)
        updates.yield(directory([pane(name: "late")]).sessions)
        _ = try await request.value
        XCTAssertNil(prompter.listing)
        updates.finish()
    }

    func testFreshLoginAndStaleOrOccupiedReturnsAskBeforeAttaching() async throws {
        let original = pane()
        for (isReturn, current) in [(false, [original]), (true, []),
                                    (true, [pane(id: "block:" + UUID().uuidString)]),
                                    (true, [pane(sessionID: "session:" + UUID().uuidString)]),
                                    (true, [pane(owner: "another client")])] {
            let prompter = RexPrompter()
            if isReturn { prompter.returnTo = RexLocation(original) }
            let browser = directory(current)
            let task = Task { try await prompter.choose(browser) }
            for _ in 0..<100 where prompter.request == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNotNil(prompter.request)
            task.cancel()
            do { _ = try await task.value; XCTFail("Attached without a choice") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
    }
}
