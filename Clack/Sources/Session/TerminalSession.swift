import Foundation
import ClackTransport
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
}

extension TerminalOutputSink {
    func predictionsChanged() {}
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
        /// `failure` nil = clean exit.
        case ended(failure: String?)
    }

    @Published private(set) var state: State = .idle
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
    private var runStartedAt: Date?
    let title: String

    private let factory: TransportFactory
    /// Sent once, the first time the session is running (scripted screenshots).
    private var initialInput: Data?
    /// Type `initialInput` one byte at a time, this many seconds apart (nil = at once).
    private let initialInputInterval: Double?
    private weak var sink: TerminalOutputSink?
    private var transport: (any TerminalTransport)?
    private var writer: AsyncStream<Write>.Continuation?
    private var connectTask: Task<Void, Never>?
    private var size: TerminalSize?
    /// Bumped on every (re)connect so stale tasks from an earlier attempt are ignored.
    private var attempt = 0
    /// Which predicted echo to draw, against what has been fed and drawn.
    private var predictionGate = PredictionGate()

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
        if let foregroundObserver { notifications.removeObserver(foregroundObserver) }
    }

    func attach(_ sink: TerminalOutputSink) {
        self.sink = sink
    }

    /// The terminal view's size in cells. The first report starts the session.
    func terminalResized(_ newSize: TerminalSize) {
        guard newSize.cols > 1, newSize.rows > 1 else { return }
        guard newSize != size else { return }
        size = newSize
        switch state {
        case .idle: connect()
        case .running: sendResize(newSize)
        case .connecting, .ended: break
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
        guard state == .running else { return }
        writer?.yield(.bytes(bytes))
    }

    func reconnect() {
        guard case .ended = state else { return }
        sink?.feed(Data("\r\n\u{1b}[2m[reconnecting]\u{1b}[0m\r\n".utf8))
        connect()
    }

    /// User ended the session (close button, leaving the screen).
    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        writer?.finish()
        writer = nil
        if let transport {
            Task { await transport.close() }
        }
        transport = nil
        attempt += 1
        stalledSince = nil
        endPredictions()
        if case .ended = state { return }
        noteRunEnded()
        state = .ended(failure: nil)
    }

    // MARK: -

    private func connect() {
        guard let size else { return }
        attempt += 1
        let current = attempt
        stalledSince = nil
        lastRunDuration = nil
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
        Task {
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
            self.writer?.finish()
            self.writer = nil
            self.transport = nil
            self.stalledSince = nil
            self.endPredictions()
            // A stream that finishes without `.closed` is treated as a clean exit.
            let error: Error? = closedError ?? nil
            self.noteRunEnded()
            self.state = .ended(failure: error.map(Self.describe))
        }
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
