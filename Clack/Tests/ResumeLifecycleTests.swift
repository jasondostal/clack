import ClackMosh
import ClackTransport
import Security
import SwiftTerm
import UIKit
import XCTest
@testable import Clack

// MARK: Fakes

struct FakeSuspended: Error {}
enum FakeResumeError: Error { case noAnswer, ended, rejected, stale, invalid, storeFailed }

/// A transport that can be suspended, driven by the test.
final class FakeResumableTransport: ResumableTransport, @unchecked Sendable {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let lock = NSLock()
    private var _sent = Data()
    private var _closed = false
    private var _suspended = false
    let sessionID: UUID
    /// Thrown by the next suspend (the transport goes on).
    var refuseSuspend = false
    var beforeSuspend: (@Sendable () async -> Void)?

    var sent: Data { lock.withLock { _sent } }
    var closed: Bool { lock.withLock { _closed } }
    var suspended: Bool { lock.withLock { _suspended } }

    init(sessionID: UUID = UUID(), output: String? = nil) {
        self.sessionID = sessionID
        (events, continuation) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .unbounded)
        if let output { continuation.yield(.output(Data(output.utf8))) }
    }

    func push(_ event: TransportEvent) {
        continuation.yield(event)
        if case .closed = event { continuation.finish() }
    }

    func send(_ bytes: Data) async throws { lock.withLock { _sent.append(bytes) } }
    func resize(_ size: TerminalSize) async throws {}
    func close() async {
        lock.withLock { _closed = true }
        push(.closed(nil))
    }

    func suspendForResume() async throws -> ResumeTicket {
        await beforeSuspend?()
        if refuseSuspend { throw FakeResumeError.storeFailed }
        lock.withLock { _suspended = true }
        push(.closed(FakeSuspended()))
        return ResumeTicket(sessionID: sessionID, snapshot: Data("snap-\(sessionID)".utf8), cols: 30, rows: 12)
    }
}

final class MemoryResumeStorage: ResumeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UUID: SuspendedSession] = [:]
    private var _secrets: Set<UUID> = []
    private var _forgotten: [UUID] = []

    var secrets: Set<UUID> { lock.withLock { _secrets } }
    var forgotten: [UUID] { lock.withLock { _forgotten } }
    var files: [UUID: SuspendedSession] { lock.withLock { stored } }

    func addSecret(_ id: UUID) { lock.withLock { _ = _secrets.insert(id) } }

    func save(_ record: SuspendedSession) throws {
        lock.withLock {
            stored[record.id] = record
            _secrets.insert(record.id)
        }
    }
    func records() -> [SuspendedSession] { lock.withLock { stored.values.sorted { $0.suspendedAt > $1.suspendedAt } } }
    func record(id: UUID) -> SuspendedSession? { lock.withLock { stored[id] } }
    func deleteRecord(id: UUID) { lock.withLock { _ = stored.removeValue(forKey: id) } }
    func forget(id: UUID) {
        lock.withLock {
            stored.removeValue(forKey: id)
            _secrets.remove(id)
            _forgotten.append(id)
        }
    }
    func forgetOrphans(inUse: Set<UUID>) {
        lock.withLock { _secrets = _secrets.filter { stored[$0] != nil || inUse.contains($0) } }
    }
}

/// Answers resumes with what the test queued, optionally holding each until released.
final class FakeResumeEngine: ResumeEngine, @unchecked Sendable {
    enum Answer { case transport(FakeResumableTransport), failure(FakeResumeError) }
    private let lock = NSLock()
    private var answers: [Answer] = []
    private var _calls: [(snapshot: Data, size: TerminalSize, timeout: Double)] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    var hold = false

    var calls: [(snapshot: Data, size: TerminalSize, timeout: Double)] { lock.withLock { _calls } }
    var waiting: Int { lock.withLock { held.count } }

    func queue(_ answer: Answer) { lock.withLock { answers.append(answer) } }
    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let w = held
            held = []
            return w
        }
        waiters.forEach { $0.resume() }
    }

    func resume(snapshot: Data, size: TerminalSize, contactTimeout: Double) async throws -> any TerminalTransport {
        lock.withLock { _calls.append((snapshot, size, contactTimeout)) }
        if hold { await withCheckedContinuation { c in lock.withLock { held.append(c) } } }
        let answer = lock.withLock { answers.isEmpty ? Answer.failure(.noAnswer) : answers.removeFirst() }
        switch answer {
        case .transport(let t): return t
        case .failure(let e): throw e
        }
    }

    func classify(_ error: Error) -> ResumeFailure {
        switch error as? FakeResumeError {
        case .noAnswer: return .unreachable
        case .ended: return .ended
        case .rejected: return .rejected
        case .stale: return .stale
        case .invalid: return .unreadable
        case .storeFailed: return .storeFailed
        case nil: return .other("\(error)")
        }
    }
}

@MainActor
private final class RecordingSink: TerminalOutputSink {
    var fed: [String] = []
    var preview: ScreenPreview? = ScreenPreview(rows: [Data("$ echo hi".utf8), Data("hi".utf8)], cursorRow: 2, cursorCol: 2)
    func feed(_ data: Data) { fed.append(String(decoding: data, as: UTF8.self)) }
    func screenPreview() -> ScreenPreview? { preview }
}

@MainActor
private func waitUntil(timeout: TimeInterval = 2, _ what: String = "", file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { XCTFail("timed out waiting: \(what)", file: file, line: line); return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

// MARK: Lifecycle

@MainActor
final class ResumeCoordinatorTests: XCTestCase {
    private let host = HostProfile(name: "box", hostname: "box.example", username: "me", auth: .password, carrier: .mosh)
    private var storage: MemoryResumeStorage!
    private var engine: FakeResumeEngine!
    private var coordinator: ResumeCoordinator!

    override func setUp() async throws {
        storage = MemoryResumeStorage()
        engine = FakeResumeEngine()
        coordinator = ResumeCoordinator(storage: storage, engine: engine, contactTimeout: 7)
    }

    /// A running session over `transport`, attached to the coordinator (or not: SSH).
    private func running(_ transport: any TerminalTransport, attach: Bool = true,
                         fresh: (@MainActor () -> any TerminalTransport)? = nil) async throws -> (TerminalSession, RecordingSink) {
        var first: (any TerminalTransport)? = transport
        let session = TerminalSession(title: "box", notifications: NotificationCenter()) { _ in
            if let t = first { first = nil; return t }
            return fresh?() ?? FakeResumableTransport()
        }
        let sink = RecordingSink()
        session.attach(sink)
        if attach { coordinator.attach(session, context: ResumeContext(host: host, isSavedHost: true, title: "box")) }
        session.terminalResized(TerminalSize(cols: 30, rows: 12))
        try await waitUntil("running") { session.state == .running }
        return (session, sink)
    }

    private func record(id: UUID = UUID(), at date: Date = Date(), autoResume: Bool = true) -> SuspendedSession {
        SuspendedSession(id: id, host: host, isSavedHost: true, title: "box", suspendedAt: date, reason: .background,
                         autoResume: autoResume,
                         preview: ScreenPreview(rows: [Data("left here".utf8)], cursorRow: 0, cursorCol: 9),
                         snapshot: Data("snap".utf8), cols: 30, rows: 12)
    }

    func testBackgroundSuspendsResumableSessionsAndLeavesOthersRunning() async throws {
        let mosh = FakeResumableTransport()
        let (session, sink) = try await running(mosh)
        let ssh = FakePredictiveTransport()
        let (sshSession, _) = try await running(ssh, attach: false)

        await coordinator.enteredBackground()

        XCTAssertTrue(mosh.suspended)
        XCTAssertEqual(session.state, .suspended)
        XCTAssertNotNil(session.suspendedSince)
        let stored = try XCTUnwrap(storage.files[mosh.sessionID])
        XCTAssertEqual(stored.snapshot, Data("snap-\(mosh.sessionID)".utf8))
        XCTAssertEqual(stored.preview?.rows.first, Data("$ echo hi".utf8), "the screen, for a cold launch")
        XCTAssertEqual(stored.reason, .background)
        XCTAssertTrue(stored.autoResume)
        XCTAssertEqual(stored.host, host)
        XCTAssertEqual(sshSession.state, .running, "SSH isn't resumable: untouched")
        XCTAssertTrue(coordinator.parked.isEmpty, "on screen, not parked")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.state, .suspended, "the suspended transport's end is not the session's")
        withExtendedLifetime(sink) {}
    }

    func testForegroundResumesIntoTheSameTerminal() async throws {
        let mosh = FakeResumableTransport()
        let (session, sink) = try await running(mosh)
        await coordinator.enteredBackground()
        let fedBefore = sink.fed.count

        let next = FakeResumableTransport(sessionID: mosh.sessionID, output: "\u{1b}[0m\u{1b}[H\u{1b}[2Jrestored")
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        await coordinator.settle()

        XCTAssertEqual(session.state, .running)
        XCTAssertNil(session.suspendedSince)
        XCTAssertEqual(engine.calls.count, 1)
        XCTAssertEqual(engine.calls[0].snapshot, Data("snap-\(mosh.sessionID)".utf8))
        XCTAssertEqual(engine.calls[0].size, TerminalSize(cols: 30, rows: 12), "the terminal's size")
        XCTAssertEqual(engine.calls[0].timeout, 7)
        try await waitUntil("restore fed") { sink.fed.count > fedBefore }
        XCTAssertTrue(sink.fed.last?.hasSuffix("restored") == true, "the same sink: the same terminal view")
        XCTAssertFalse(sink.fed.dropFirst(fedBefore).contains { $0.contains("left here") }, "no preview in-process")
        XCTAssertNil(storage.files[mosh.sessionID], "the snapshot is used up")
        XCTAssertTrue(storage.secrets.contains(mosh.sessionID), "the running transport keeps its secret")

        // Ends for real later: everything goes.
        next.push(.closed(nil))
        try await waitUntil("ended") { session.state == .ended(failure: nil) }
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID))
    }

    func testTypingWhileReconnectingIsSentOnceRunning() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.hold = true
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        try await waitUntil("asked") { engine.waiting == 1 }
        XCTAssertEqual(session.state, .resuming)
        session.userInput(Data("ls".utf8))
        engine.release()
        await coordinator.settle()
        try await waitUntil("sent") { next.sent == Data("ls".utf8) }
    }

    func testUnreachableKeepsTheSnapshotAndTryAgainWorks() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        engine.queue(.failure(.noAnswer))
        coordinator.enteringForeground()
        await coordinator.settle()

        XCTAssertEqual(session.resumeIssue?.kind, .unreachable)
        XCTAssertEqual(session.resumeIssue?.title, "Can't reach box")
        XCTAssertTrue(session.resumeIssue?.message.contains("7 s") == true)
        guard case .ended = session.state else { return XCTFail("\(session.state)") }
        XCTAssertNotNil(storage.files[mosh.sessionID], "kept for another try")
        XCTAssertEqual(storage.files[mosh.sessionID]?.autoResume, false, "not retried at every launch")

        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.queue(.transport(next))
        coordinator.retry(session)
        XCTAssertEqual(session.state, .resuming)
        await coordinator.settle()
        XCTAssertEqual(session.state, .running)
        XCTAssertNil(session.resumeIssue)
        XCTAssertNil(storage.files[mosh.sessionID])
    }

    func testAGoneSessionIsDeletedAndLogInAgainStartsFresh() async throws {
        for (failure, title) in [(FakeResumeError.ended, "Session ended"), (.rejected, "Can't resume"),
                                 (.stale, "Can't resume"), (.invalid, "Can't resume"), (.storeFailed, "Session stopped")] {
            let mosh = FakeResumableTransport()
            var freshLogins = 0
            let (session, _) = try await running(mosh, fresh: { freshLogins += 1; return FakeResumableTransport() })
            await coordinator.enteredBackground()
            engine.queue(.failure(failure))
            coordinator.enteringForeground()
            await coordinator.settle()
            XCTAssertEqual(session.resumeIssue?.kind, .gone, "\(failure)")
            XCTAssertEqual(session.resumeIssue?.title, title, "\(failure)")
            XCTAssertNil(storage.files[mosh.sessionID], "\(failure)")
            XCTAssertFalse(storage.secrets.contains(mosh.sessionID), "\(failure)")

            coordinator.startFresh(session)
            try await waitUntil("fresh login") { session.state == .running }
            XCTAssertEqual(freshLogins, 1)
            XCTAssertNil(session.resumeIssue)
            session.disconnect()
        }
    }

    func testStartFreshAfterUnreachableDropsTheOldSession() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        engine.queue(.failure(.noAnswer))
        coordinator.enteringForeground()
        await coordinator.settle()
        coordinator.startFresh(session)
        XCTAssertNil(storage.files[mosh.sessionID])
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID))
        try await waitUntil("fresh login") { session.state == .running }
    }

    func testHostsKeepsAnUnreachableSessionForLater() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        engine.queue(.failure(.noAnswer))
        coordinator.enteringForeground()
        await coordinator.settle()
        coordinator.keepForLater(session)
        session.disconnect()   // the screen goes away
        await coordinator.settle()
        XCTAssertEqual(engine.calls.count, 1, "not ended")
        XCTAssertEqual(coordinator.parked.map(\.id), [mosh.sessionID], "listed on the hosts screen")
        XCTAssertTrue(storage.secrets.contains(mosh.sessionID))
    }

    func testClosingARunningSessionDeletesWhatWasStored() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        await coordinator.settle()
        session.disconnect()
        try await waitUntil("closed") { next.closed }
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID))
        XCTAssertTrue(storage.forgotten.contains(mosh.sessionID))
    }

    func testClosingWhileReconnectingClosesTheSessionWhenItAnswers() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.hold = true
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        try await waitUntil("asked") { engine.waiting == 1 }
        session.disconnect()
        engine.release()
        await coordinator.settle()
        XCTAssertTrue(next.closed, "resume, then close")
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID), "then delete")
        XCTAssertNil(coordinator.notice)
    }

    func testClosingWhileReconnectingToAnUnreachableServerSaysItMayLinger() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        engine.hold = true
        engine.queue(.failure(.noAnswer))
        coordinator.enteringForeground()
        try await waitUntil("asked") { engine.waiting == 1 }
        session.disconnect()
        engine.release()
        await coordinator.settle()
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID), "deleted locally")
        XCTAssertNil(storage.files[mosh.sessionID])
        XCTAssertEqual(coordinator.notice?.title, "Removed from this phone")
        XCTAssertTrue(coordinator.notice?.message.contains("up to a week") == true)
    }

    func testClosingAfterAnUnreachableResumeTriesToEndItProperly() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        engine.queue(.failure(.noAnswer))
        coordinator.enteringForeground()
        await coordinator.settle()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.queue(.transport(next))
        session.disconnect()   // X on the failure card
        await coordinator.settle()
        XCTAssertEqual(engine.calls.count, 2)
        XCTAssertEqual(engine.calls[1].size, TerminalSize(cols: 30, rows: 12), "the snapshot's size: no resize sent")
        XCTAssertTrue(next.closed)
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID))
    }

    func testBackgroundWaitsForAResumeInFlightThenSuspendsIt() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.hold = true
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        try await waitUntil("asked") { engine.waiting == 1 }
        let background = Task { await coordinator.enteredBackground() }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(next.suspended, "not before the resume is done")
        engine.release()
        await background.value
        XCTAssertTrue(next.suspended, "then suspended again: one transport at a time")
        XCTAssertEqual(session.state, .suspended)
        XCTAssertNotNil(storage.files[mosh.sessionID])
    }

    func testARefusedSuspendLeavesTheSessionRunning() async throws {
        let mosh = FakeResumableTransport()
        mosh.refuseSuspend = true
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        XCTAssertEqual(session.state, .running)
        XCTAssertTrue(storage.files.isEmpty)
        try await session.userInputThenWait(Data("x".utf8)) { mosh.sent == Data("x".utf8) }
    }

    func testColdLaunchListsStoredSessionsAndReopensTheNewestOnce() async throws {
        let older = record(at: Date(timeIntervalSinceNow: -3600), autoResume: false)
        let newer = record(at: Date(timeIntervalSinceNow: -60))
        try storage.save(older)
        try storage.save(newer)
        let orphan = UUID()
        storage.addSecret(orphan)

        let reopen = coordinator.sessionToReopenAtLaunch()
        XCTAssertEqual(reopen?.id, newer.id)
        XCTAssertEqual(coordinator.parked.map(\.id), [newer.id, older.id], "newest first")
        XCTAssertFalse(storage.secrets.contains(orphan), "a secret without a snapshot is cleaned up")

        // Opening it: a fresh terminal shows the preview, then resumes once it has a size.
        let session = TerminalSession(title: "box", notifications: NotificationCenter()) { _ in FakeResumableTransport() }
        let sink = RecordingSink()
        let next = FakeResumableTransport(sessionID: newer.id, output: "restored")
        engine.queue(.transport(next))
        coordinator.attach(session, context: ResumeContext(host: host, isSavedHost: true, title: "box"), resuming: newer)
        XCTAssertEqual(session.state, .resuming, "before any size: it must not log in instead")
        XCTAssertEqual(coordinator.parked.map(\.id), [older.id], "on screen now")
        XCTAssertEqual(storage.files[newer.id]?.autoResume, true)
        session.attach(sink)
        XCTAssertTrue(sink.fed.isEmpty, "not into the view's initial 1x1 grid: it would be clipped for good")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(engine.calls.isEmpty, "waits for the terminal's size")
        XCTAssertEqual(storage.files[newer.id]?.autoResume, false, "tried once")
        session.terminalResized(TerminalSize(cols: 40, rows: 20))
        XCTAssertTrue(sink.fed.first?.contains("left here") == true, "the screen it was left at, once sized")
        await coordinator.settle()
        XCTAssertEqual(engine.calls.first?.size, TerminalSize(cols: 40, rows: 20))
        try await waitUntil("restore fed") { sink.fed.count == 2 }
        XCTAssertEqual(sink.fed.last, "restored", "the restore output after the preview")
        XCTAssertEqual(session.state, .running)
        XCTAssertNil(storage.files[newer.id])

        // The next launch reopens nothing by itself: the older one never asked to be.
        let again = ResumeCoordinator(storage: storage, engine: engine)
        XCTAssertNil(again.sessionToReopenAtLaunch())
        XCTAssertEqual(again.parked.map(\.id), [older.id])
    }

    func testClosingAStoredSessionBeforeItHasASizeEndsIt() async throws {
        let stored = record()
        try storage.save(stored)
        coordinator.loadStored()
        let session = TerminalSession(title: "box", notifications: NotificationCenter()) { _ in FakeResumableTransport() }
        coordinator.attach(session, context: ResumeContext(host: host, isSavedHost: true, title: "box"), resuming: stored)
        let next = FakeResumableTransport(sessionID: stored.id)
        engine.queue(.transport(next))
        session.disconnect()
        await coordinator.settle()
        XCTAssertTrue(next.closed, "resumed out of sight, closed")
        XCTAssertNil(storage.files[stored.id])
        XCTAssertTrue(coordinator.parked.isEmpty)
    }

    func testEndingAStoredSessionFromTheHostsScreen() async throws {
        let reachable = record(at: Date(timeIntervalSinceNow: -10))
        let unreachable = record(at: Date(timeIntervalSinceNow: -20))
        let over = record(at: Date(timeIntervalSinceNow: -30))
        for r in [reachable, unreachable, over] { try storage.save(r) }
        coordinator.loadStored()

        let next = FakeResumableTransport(sessionID: reachable.id)
        engine.queue(.transport(next))
        coordinator.end(reachable)
        XCTAssertTrue(coordinator.ending.contains(reachable.id))
        await coordinator.settle()
        XCTAssertTrue(next.closed)
        XCTAssertFalse(coordinator.ending.contains(reachable.id))
        XCTAssertNil(coordinator.notice)

        engine.queue(.failure(.ended))
        coordinator.end(over)
        await coordinator.settle()
        XCTAssertNil(coordinator.notice, "already over: nothing to say")

        engine.queue(.failure(.noAnswer))
        coordinator.end(unreachable)
        await coordinator.settle()
        XCTAssertEqual(coordinator.notice?.title, "Removed from this phone")
        XCTAssertTrue(storage.files.isEmpty)
        XCTAssertTrue(storage.secrets.isEmpty)
        XCTAssertTrue(coordinator.parked.isEmpty)
    }

    func testTerminatingSuspendsSynchronouslyAndKeepsItWithoutReopening() async throws {
        let mosh = FakeResumableTransport()
        let (session, sink) = try await running(mosh)
        coordinator.terminating(timeout: 2)
        XCTAssertTrue(mosh.suspended, "done before returning")
        let stored = try XCTUnwrap(storage.files[mosh.sessionID])
        XCTAssertEqual(stored.reason, .quit)
        XCTAssertFalse(stored.autoResume, "the user chose to quit")
        XCTAssertNotNil(stored.preview)
        let next = ResumeCoordinator(storage: storage, engine: engine)
        XCTAssertNil(next.sessionToReopenAtLaunch())
        XCTAssertEqual(next.parked.map(\.id), [mosh.sessionID])
        withExtendedLifetime((session, sink)) {}
    }

    func testTerminatingLetsEachSessionFreezeWithoutWaitingForAnother() async throws {
        let first = FakeResumableTransport(), second = FakeResumableTransport()
        let (readyA, signalA) = AsyncStream<Void>.makeStream()
        let (readyB, signalB) = AsyncStream<Void>.makeStream()
        defer { signalA.finish(); signalB.finish() }
        // No timing assumptions or dependency on the entries' dictionary order.
        // Both must be allowed to begin before either can finish.
        first.beforeSuspend = {
            signalA.finish()
            for await _ in readyB {}
        }
        second.beforeSuspend = {
            signalB.finish()
            for await _ in readyA {}
        }
        let a = try await running(first)
        let b = try await running(second)
        coordinator.terminating(timeout: 2)
        XCTAssertEqual(Set(storage.files.keys), [first.sessionID, second.sessionID])
        XCTAssertTrue(storage.files.values.allSatisfy { $0.reason == .quit && !$0.autoResume })
        withExtendedLifetime((a, b)) {}
    }

    func testAResumedSessionThatEndsByItselfLeavesNothingStored() async throws {
        let mosh = FakeResumableTransport()
        let (session, _) = try await running(mosh)
        await coordinator.enteredBackground()
        let next = FakeResumableTransport(sessionID: mosh.sessionID)
        engine.queue(.transport(next))
        coordinator.enteringForeground()
        await coordinator.settle()
        next.push(.closed(FakeResumeError.storeFailed))
        try await waitUntil("ended") { if case .ended = session.state { return true } else { return false } }
        XCTAssertFalse(storage.secrets.contains(mosh.sessionID))
    }
}

private extension TerminalSession {
    func userInputThenWait(_ bytes: Data, until: () -> Bool) async throws {
        userInput(bytes)
        try await waitUntil("sent", until)
    }
}

// MARK: Copy

final class ResumeCopyTests: XCTestCase {
    func testReconnectingBanner() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(LinkHealth.reconnectingText(suspendedSince: nil, now: now), "Reconnecting")
        XCTAssertEqual(LinkHealth.reconnectingText(suspendedSince: now.addingTimeInterval(-20), now: now), "Reconnecting")
        XCTAssertEqual(LinkHealth.reconnectingText(suspendedSince: now.addingTimeInterval(-185), now: now), "Reconnecting · away 3 min")
        XCTAssertEqual(LinkHealth.reconnectingText(suspendedSince: now.addingTimeInterval(-7500), now: now), "Reconnecting · away 2 h 05 min")
        XCTAssertEqual(LinkHealth.reconnectingText(suspendedSince: now.addingTimeInterval(-3 * 86_400), now: now), "Reconnecting · away 3 d")
        XCTAssertEqual(LinkHealth.State.reconnecting.spoken, "Reconnecting to the session")
    }

    func testOnlyMoshTargetsAreLookedAfter() {
        let ssh = HostProfile(name: "a", hostname: "a.example", username: "u", auth: .password, carrier: .ssh)
        let mosh = HostProfile(name: "b", hostname: "b.example", username: "u", auth: .password, carrier: .mosh)
        XCTAssertEqual(SessionTarget.host(ssh).login?.host, ssh)
        XCTAssertEqual(SessionTarget.quick(mosh).login?.isSaved, false)
        XCTAssertNil(SessionTarget.demo.login)
        XCTAssertEqual(SessionTarget.host(ssh).carrierLabel, "ssh")
    }
}
