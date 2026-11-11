import Foundation
import ClackTransport

/// Produces a live transport for a session, given the terminal size at the time.
/// SSH, mosh or the demo all hide behind this; the terminal screen never knows which.
typealias TransportFactory = @MainActor (TerminalSize) async throws -> any TerminalTransport

/// Where the terminal emulator gets fed. The SwiftTerm view implements it.
@MainActor
protocol TerminalOutputSink: AnyObject {
    func feed(_ data: Data)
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
    /// True once the session has been running at least once (for "save this host?").
    private(set) var hasRun = false
    let title: String

    private let factory: TransportFactory
    /// Sent once, the first time the session is running (scripted screenshots).
    private var initialInput: Data?
    private weak var sink: TerminalOutputSink?
    private var transport: (any TerminalTransport)?
    private var writer: AsyncStream<Write>.Continuation?
    private var connectTask: Task<Void, Never>?
    private var size: TerminalSize?
    /// Bumped on every (re)connect so stale tasks from an earlier attempt are ignored.
    private var attempt = 0

    private enum Write {
        case bytes(Data)
        case resize(TerminalSize)
    }

    init(title: String, initialInput: Data? = nil, factory: @escaping TransportFactory) {
        self.title = title
        self.initialInput = initialInput
        self.factory = factory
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
        case .running: writer?.yield(.resize(newSize))
        case .connecting, .ended: break
        }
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
        if case .ended = state { return }
        state = .ended(failure: nil)
    }

    // MARK: -

    private func connect() {
        guard let size else { return }
        attempt += 1
        let current = attempt
        stalledSince = nil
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

    private func run(_ transport: any TerminalTransport, attempt current: Int) {
        self.transport = transport
        state = .running
        hasRun = true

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
        if let size { writer.yield(.resize(size)) }
        if let initialInput {
            // After the keyboard, rotation and the remote prompt have settled.
            self.initialInput = nil
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                writer.yield(.bytes(initialInput))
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
                case .connectivity(.live):
                    self.stalledSince = nil
                case .connectivity(.stalled(let since)):
                    self.stalledSince = since
                case .closed(let error):
                    closedError = .some(error)
                }
            }
            guard let self, self.attempt == current else { return }
            self.writer?.finish()
            self.writer = nil
            self.transport = nil
            self.stalledSince = nil
            // A stream that finishes without `.closed` is treated as a clean exit.
            let error: Error? = closedError ?? nil
            self.state = .ended(failure: error.map(Self.describe))
        }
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
