import Foundation
import ClackTransport
import ClackRex
import UIKit

/// Produces a live transport for a session, given the terminal size at the time.
/// SSH, mosh or the demo all hide behind this; the terminal screen never knows which.
typealias TransportFactory = @MainActor (TerminalSize) async throws -> any TerminalTransport

/// Where the terminal emulator gets fed. The SwiftTerm view implements it.
@MainActor
protocol TerminalOutputSink: AnyObject {
    func feed(_ data: Data)
    /// What `visiblePrediction` returns may have changed (an overlay arrived, a resize
    /// went out, a new transport started); redraw the overlay when it is safe to.
    func predictionsChanged()
    /// The live screen (no scrollback), to show again in a fresh terminal after a cold
    /// launch while a suspended session reconnects. nil if there is nothing to copy.
    func screenPreview() -> ScreenPreview?
}

extension TerminalOutputSink {
    func predictionsChanged() {}
    func screenPreview() -> ScreenPreview? { nil }
}

/// One terminal session's lifecycle, driven only through `TerminalTransport`:
/// output events go to the sink, input and resizes go to the transport through
/// one serial writer (so keystrokes can't be reordered), and the single
/// `.closed` event moves the session to `.ended`.
@MainActor
final class TerminalSession: ObservableObject {
    enum State: Equatable {
        /// Waiting for the terminal view to report its first size.
        case idle
        case connecting
        case running
        /// Frozen for a later resume (the app went to the background); the terminal keeps
        /// showing the last screen. Only over a `ResumableTransport`.
        case suspended
        /// Continuing a suspended session: the last screen stays up until the server
        /// answers, then the transport redraws it (starting with a reset) and goes on.
        case resuming
        /// `failure` nil = clean exit.
        case ended(failure: String?)
    }

    @Published private(set) var state: State = .idle
    /// Only true for a failed Rex handshake after SSH authentication.
    private(set) var rexUnavailable = false
    /// Set while a running session hears nothing from the server (mosh only). The
    /// session is still open and the terminal still usable; nil again on `.live`.
    @Published private(set) var stalledSince: Date?
    /// True while the running transport offers predicted local echo.
    @Published private(set) var offersPredictions = false
    /// How predictions show; applied live to a transport that offers them.
    @Published private(set) var predictionMode: PredictionMode
    /// What the session bar's bolt shows: off, armed, or covering (predicted typing on
    /// screen now or within the last second). Changes only on transitions.
    @Published private(set) var predictionActivity: PredictionIndicator.State = .armed
    private var predictionIndicator = PredictionIndicator()
    private var indicatorTimer: Task<Void, Never>?
    /// The clock the indicator runs on (tests replace it).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// True once the session has been running at least once (for "save this host?").
    private(set) var hasRun = false
    /// How long the last run lasted, once it has ended (the ended card).
    @Published private(set) var lastRunDuration: TimeInterval?
    /// Since when the session has been suspended (shown while it reconnects).
    @Published private(set) var suspendedSince: Date?
    /// Why a resume failed, in the user's terms; shown instead of the ended card.
    @Published private(set) var resumeIssue: ResumeIssue?
    /// The user is closing the session (X, Cancel, leaving the screen): told the state it
    /// was in, before anything changes. The resume coordinator ends a suspended session
    /// properly and deletes what was stored for it.
    var onUserClose: (@MainActor (State) -> Void)?
    /// A run ended (the remote side exited, the link failed, or the user closed it);
    /// not called when the session was suspended.
    var onRunEnded: (@MainActor (Error?) -> Void)?
    private var runStartedAt: Date?
    let title: String

    private let factory: TransportFactory
    /// Sent once, the first time the session is running (scripted screenshots).
    private var initialInput: Data?
    /// Type `initialInput` one byte at a time, this many seconds apart (nil = at once).
    private let initialInputInterval: Double?
    private weak var sink: TerminalOutputSink?
    private var transport: (any TerminalTransport)? {
        didSet {
            let rex = transport as? RexTransport
            if rexPane != rex?.pane { rexPane = rex?.pane }
            reportTask?.cancel()
            reportTask = nil
            if rexStatus != nil { rexStatus = nil }
            guard let rex else { return }
            let updates = rex.statusUpdates
            reportTask = Task { [weak self, weak rex] in
                for await report in updates {
                    guard !Task.isCancelled, let self, let rex, self.transport === rex else { return }
                    if self.rexStatus != report { self.rexStatus = report }
                }
            }
        }
    }
    @Published private(set) var rexPane: RexPane?
    @Published private(set) var rexStatus: RexProgramStatus?
    private var reportTask: Task<Void, Never>?
    private var writer: AsyncStream<Write>.Continuation?
    private var writerTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var size: TerminalSize?
    /// Bumped on every (re)connect so stale tasks from an earlier attempt are ignored.
    private var attempt = 0
    /// Which predicted echo to draw, against what has been fed and drawn.
    private var predictionGate = PredictionGate()
    /// A preview to draw once the terminal has its real size: SwiftTerm's view starts as
    /// a 1x1 grid, and a screen fed into that is clipped to one cell for good.
    private var pendingPreview: ScreenPreview?
    /// Waiting for the first size (a resume prepared before the terminal laid out).
    private var sizeWaiters: [CheckedContinuation<TerminalSize?, Never>] = []
    /// True while `suspend()` waits for the transport: its event stream ends with the
    /// suspension, which is not the end of the session.
    private var suspending = false
    /// The stream ended (for another reason) while a suspend was in flight.
    private var endedWhileSuspending: (attempt: Int, error: Error?)?
    /// Typed while reconnecting; sent once the session is running again.
    private var inputWhileResuming = Data()
    static let maxInputWhileResuming = 4096

    private enum Write {
        case bytes(Data)
        case resize(TerminalSize)
    }

    /// After returning to the foreground, a stall report this fresh is held back: after
    /// a suspension the link reports "stalled" before the first reply to our roam
    /// could arrive, and the banner would flash for one round trip.
    let stallGraceAfterResume: TimeInterval
    private var resumedAt: Date?
    /// A stall reported but held back by the grace period.
    private var heldStall: Date?
    private let notifications: NotificationCenter
    private var foregroundObserver: NSObjectProtocol?

    /// `notifications`: where "the app is returning to the foreground" is heard.
    init(title: String, initialInput: Data? = nil, initialInputInterval: Double? = nil,
         predictionMode: PredictionMode = .adaptive,
         notifications: NotificationCenter = .default, stallGraceAfterResume: TimeInterval = 2,
         factory: @escaping TransportFactory) {
        self.stallGraceAfterResume = stallGraceAfterResume
        self.title = title
        self.initialInput = initialInput
        self.initialInputInterval = initialInputInterval
        self.predictionMode = predictionMode
        self.predictionActivity = predictionMode == .never ? .off : .armed
        self.factory = factory
        self.notifications = notifications
        foregroundObserver = notifications.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.returnedToForeground() }
        }
    }

    deinit {
        reportTask?.cancel()
        if let foregroundObserver { notifications.removeObserver(foregroundObserver) }
    }

    func attach(_ sink: TerminalOutputSink) {
        self.sink = sink
        drawPendingPreview()
    }

    private func drawPendingPreview() {
        guard let preview = pendingPreview, let sink, let size else { return }
        pendingPreview = nil
        sink.feed(preview.bytes(fittingRows: size.rows))
    }

    /// The terminal view's size in cells. The first report starts the session.
    func terminalResized(_ newSize: TerminalSize) {
        guard newSize.cols > 1, newSize.rows > 1 else { return }
        guard newSize != size else { return }
        size = newSize
        drawPendingPreview()
        let waiters = sizeWaiters
        sizeWaiters = []
        waiters.forEach { $0.resume(returning: newSize) }
        switch state {
        case .idle: connect()
        case .running: sendResize(newSize)
        case .connecting, .suspended, .resuming, .ended: break
        }
    }

    // MARK: Predictions and app lifecycle

    /// The terminal has drawn everything fed into it so far.
    func predictionFrameRendered() {
        predictionGate.frameRendered()
    }

    /// False when there is certainly nothing to draw (cheap; checked on every frame).
    var mayShowPrediction: Bool {
        state == .running && predictionMode != .never && predictionGate.hasAnything
    }

    /// True when everything fed has been drawn (a prediction can be drawn right away).
    var predictionSettled: Bool { predictionGate.isSettled }

    /// The prediction to draw over the live screen now, if any.
    func visiblePrediction(scrolledBack: Bool, cols: Int, rows: Int) -> EchoPrediction? {
        guard state == .running, predictionMode != .never else { return nil }
        return predictionGate.visible(scrolledBack: scrolledBack, cols: cols, rows: rows)
    }

    /// The prediction overlay appeared on screen or went away (transitions only).
    func predictionOverlay(visible: Bool) {
        let now = clock()
        if visible { predictionIndicator.overlayShown(at: now) } else { predictionIndicator.overlayHidden(at: now) }
        updatePredictionActivity()
    }

    private func updatePredictionActivity() {
        let now = clock()
        let state = predictionIndicator.state(mode: predictionMode, at: now)
        if state != predictionActivity { predictionActivity = state }
        indicatorTimer?.cancel()
        indicatorTimer = nil
        if let next = predictionIndicator.nextChange(after: now) {
            let wait = max(0, next - now)
            indicatorTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000) + 1_000_000)
                guard !Task.isCancelled else { return }
                self?.updatePredictionActivity()
            }
        }
    }

    func setPredictionMode(_ mode: PredictionMode) {
        guard mode != predictionMode else { return }
        predictionMode = mode
        updatePredictionActivity()
        sink?.predictionsChanged()
        if let predictive = transport as? PredictiveTransport {
            Task { await predictive.setPredictionMode(mode) }
        }
    }

    /// The app is back in the foreground: a session that may have sat on a dead socket
    /// or a changed network moves to a fresh path at once.
    func returnedToForeground() {
        resumedAt = Date()
        guard state == .running, let roaming = transport as? RoamingTransport else { return }
        Task { await roaming.roam() }
    }

    private func linkStalled(since: Date, attempt current: Int) {
        let remaining = resumedAt.map { stallGraceAfterResume - Date().timeIntervalSince($0) } ?? 0
        guard remaining > 0 else {
            stalledSince = since
            return
        }
        heldStall = since
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard let self, self.attempt == current, self.state == .running, self.heldStall == since else { return }
            self.heldStall = nil
            self.stalledSince = since
        }
    }

    private func sendResize(_ size: TerminalSize) {
        guard let writer else { return }
        predictionGate.resizeSent()
        writer.yield(.resize(size))
        sink?.predictionsChanged()
    }

    /// Bytes the terminal emulator wants to send (keys, paste, mouse reports).
    func userInput(_ bytes: Data) {
        if state == .resuming, resumeIssue == nil {
            // Held for the session it is reconnecting to (bounded: a stuck key is not a paste).
            if inputWhileResuming.count + bytes.count <= Self.maxInputWhileResuming { inputWhileResuming.append(bytes) }
            return
        }
        guard state == .running else { return }
        writer?.yield(.bytes(bytes))
    }

    func reconnect() {
        guard case .ended = state else { return }
        resumeIssue = nil
        suspendedSince = nil
        sink?.feed(Data("\r\n\u{1b}[2m[reconnecting]\u{1b}[0m\r\n".utf8))
        connect()
    }

    /// Resolve the folder at the moment Files opens. Bind to this specific
    /// connection so a later reconnect cannot redirect an in-flight lookup.
    var locateFilesDirectory: FileBrowserModel.DirectoryLookup? {
        guard let connection = transport as? RexTransport else { return nil }
        return { [weak connection] in await connection?.workingDirectory() }
    }

    func renameRexPane(to name: String) async throws {
        guard let connection = transport as? RexTransport else { throw TransportError.closed }
        let updated = try await connection.renamePane(to: name)
        guard transport === connection else { throw TransportError.closed }
        rexPane = updated
    }

    /// User ended the session (close button, leaving the screen).
    func disconnect() {
        onUserClose?(state)
        let waiters = sizeWaiters
        sizeWaiters = []
        waiters.forEach { $0.resume(returning: nil) }
        inputWhileResuming = Data()
        pendingPreview = nil
        connectTask?.cancel()
        connectTask = nil
        writer?.finish()
        writer = nil
        if let transport {
            // Detaching a persistent Rex pane must preserve input the user
            // just typed, even if it is still waiting in our serial writer.
            let drain = transport is RexTransport ? writerTask : nil
            Task {
                await drain?.value
                await transport.close()
            }
        }
        writerTask = nil
        transport = nil
        attempt += 1
        stalledSince = nil
        endPredictions()
        if case .ended = state { return }
        let wasRunning = state == .running
        noteRunEnded()
        suspendedSince = nil
        state = .ended(failure: nil)
        if wasRunning { onRunEnded?(nil) }
    }

    // MARK: Suspend and resume

    /// True while running over a transport that can be suspended.
    var canSuspend: Bool { state == .running && transport is ResumableTransport }

    /// The running transport, if it can be suspended (for the synchronous last-moment
    /// suspend when the app is terminated; the session itself is not updated then).
    var resumableTransport: ResumableTransport? { state == .running ? transport as? ResumableTransport : nil }

    /// The live screen, to show again after a cold launch.
    func screenPreview() -> ScreenPreview? { sink?.screenPreview() }

    /// Freezes the running session for a later resume (see `ResumableTransport`). The
    /// terminal keeps its screen; the state becomes `.suspended`. Throws, leaving the
    /// session running, if the transport can't be suspended or refuses.
    func suspend(at date: Date = Date()) async throws -> ResumeTicket {
        guard state == .running, let resumable = transport as? ResumableTransport else { throw NotResumable() }
        let current = attempt
        suspending = true
        let ticket: ResumeTicket
        do {
            ticket = try await resumable.suspendForResume()
        } catch {
            suspending = false
            // Still running, unless the stream ended for another reason meanwhile.
            if let ended = endedWhileSuspending {
                endedWhileSuspending = nil
                if ended.attempt == attempt { finishRun(closedError: ended.error) }
            }
            throw error
        }
        suspending = false
        endedWhileSuspending = nil
        if attempt == current {
            attempt += 1
            writer?.finish()
            writer = nil
            transport = nil
            stalledSince = nil
            heldStall = nil
            endPredictions()
            suspendedSince = date
            state = .suspended
        }
        return ticket
    }

    /// Marks the session as about to continue a suspended one, before the terminal has
    /// reported a size (so it doesn't log in instead). `preview` (a cold launch: the
    /// terminal is fresh) is drawn meanwhile.
    func prepareToResume(preview: ScreenPreview?, suspendedAt: Date?) {
        resumeIssue = nil
        stalledSince = nil
        lastRunDuration = nil
        if let suspendedAt { suspendedSince = suspendedAt }
        state = .resuming
        pendingPreview = preview
        drawPendingPreview()
    }

    /// How `resume(using:)` ended, when it did not throw.
    enum ResumeOutcome: Equatable {
        /// Running again.
        case running
        /// The user closed the session before a transport was asked for: the session is
        /// still suspended at the server.
        case closedBeforeContact
        /// The user closed the session while the transport was being made; it came and
        /// has been closed (the session is over at the server).
        case closedAfterContact
    }

    /// Continues a suspended session in this terminal with a transport from `factory`
    /// (given the terminal's size, once it has one). Throws what `factory` threw, leaving
    /// the session ended (unless the user closed it meanwhile); the caller then says why
    /// with `showResumeIssue`.
    @discardableResult
    func resume(using factory: @escaping TransportFactory) async throws -> ResumeOutcome {
        if state != .resuming { prepareToResume(preview: nil, suspendedAt: nil) }
        attempt += 1
        let current = attempt
        guard let size = await firstSize(), attempt == current else { return .closedBeforeContact }
        let transport: any TerminalTransport
        do {
            transport = try await factory(size)
        } catch {
            guard attempt == current else { throw error }
            inputWhileResuming = Data()
            state = .ended(failure: Self.describe(error))
            throw error
        }
        guard attempt == current else {
            await transport.close()
            return .closedAfterContact
        }
        suspendedSince = nil
        run(transport, attempt: current)
        let typed = inputWhileResuming
        inputWhileResuming = Data()
        if !typed.isEmpty { writer?.yield(.bytes(typed)) }
        return .running
    }

    /// Says why the last resume failed (the session is ended; the card shows it).
    func showResumeIssue(_ issue: ResumeIssue) {
        resumeIssue = issue
        if case .ended = state {} else { state = .ended(failure: issue.message) }
    }

    private func firstSize() async -> TerminalSize? {
        if let size { return size }
        return await withCheckedContinuation { sizeWaiters.append($0) }
    }

    // MARK: -

    private func connect() {
        guard let size else { return }
        attempt += 1
        let current = attempt
        stalledSince = nil
        lastRunDuration = nil
        rexUnavailable = false
        state = .connecting
        connectTask = Task { [weak self, factory] in
            do {
                let transport = try await factory(size)
                guard let self, self.attempt == current, !Task.isCancelled else {
                    await transport.close()
                    return
                }
                self.run(transport, attempt: current)
            } catch {
                guard let self, self.attempt == current else { return }
                self.rexUnavailable = error is RexUnavailable
                self.state = .ended(failure: Self.describe(error))
            }
        }
    }

    private func endPredictions() {
        predictionGate.reset()
        offersPredictions = false
        predictionIndicator.reset()
        updatePredictionActivity()
        sink?.predictionsChanged()
    }

    private func run(_ transport: any TerminalTransport, attempt current: Int) {
        self.transport = transport
        state = .running
        hasRun = true
        runStartedAt = Date()
        predictionGate.reset()

        // Serial writer: one task, awaiting each write before the next.
        let (writes, writer) = AsyncStream.makeStream(of: Write.self, bufferingPolicy: .unbounded)
        self.writer = writer
        writerTask = Task {
            for await write in writes {
                do {
                    switch write {
                    case .bytes(let data): try await transport.send(data)
                    case .resize(let size): try await transport.resize(size)
                    }
                } catch {
                    // A write after close fails; the `.closed` event reports why.
                }
            }
        }
        // The terminal may have been resized while we were connecting.
        if let size { sendResize(size) }

        if let predictive = transport as? PredictiveTransport {
            offersPredictions = true
            let mode = predictionMode
            let updates = predictive.predictionUpdates()
            Task { await predictive.setPredictionMode(mode) }
            Task { [weak self] in
                for await prediction in updates {
                    guard let self, self.attempt == current else { break }
                    self.predictionGate.received(prediction)
                    self.sink?.predictionsChanged()
                }
            }
        }
        if let initialInput {
            // After the keyboard, rotation and the remote prompt have settled.
            self.initialInput = nil
            let interval = initialInputInterval
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let interval else {
                    writer.yield(.bytes(initialInput))
                    return
                }
                for byte in initialInput {
                    writer.yield(.bytes(Data([byte])))
                    try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                }
            }
        }

        // Event pump: the transport's single consumer.
        Task { [weak self] in
            var closedError: Error?? = nil
            for await event in transport.events {
                guard let self, self.attempt == current else { break }
                switch event {
                case .output(let data):
                    self.sink?.feed(data)
                    self.predictionGate.outputFed()
                case .connectivity(.live):
                    self.heldStall = nil
                    self.stalledSince = nil
                case .connectivity(.stalled(let since)):
                    self.linkStalled(since: since, attempt: current)
                case .closed(let error):
                    closedError = .some(error)
                }
            }
            guard let self, self.attempt == current else { return }
            // A stream that finishes without `.closed` is treated as a clean exit.
            let error: Error? = closedError ?? nil
            if self.suspending {
                // Most likely the suspension itself; `suspend()` decides.
                self.endedWhileSuspending = (current, error)
                return
            }
            self.finishRun(closedError: error)
        }
    }

    private func finishRun(closedError error: Error?) {
        writerTask = nil
        writer?.finish()
        writer = nil
        transport = nil
        stalledSince = nil
        endPredictions()
        noteRunEnded()
        state = .ended(failure: error.map(Self.describe))
        onRunEnded?(error)
    }

    private func noteRunEnded() {
        if let runStartedAt { lastRunDuration = Date().timeIntervalSince(runStartedAt) }
        runStartedAt = nil
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? TransportError {
            switch error {
            case .closed: return "The connection is closed."
            case .connectFailed(let reason): return "Could not connect: \(reason)"
            case .connectionLost(let reason): return "Connection lost: \(reason)"
            case .authFailed(let reason): return "Authentication failed: \(reason)"
            case .hostKeyMismatch(let expected, let got):
                return "The server's host key changed.\nTrusted: \(expected)\nPresented: \(got)"
            case .hostKeyRejected: return "Host key not trusted, so the connection was not made."
            }
        }
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return description
        }
        return String(describing: error)
    }
}
