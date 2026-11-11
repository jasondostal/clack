import Foundation

/// Terminal dimensions in character cells (pixel sizes are advisory; 0 = unknown).
public struct TerminalSize: Equatable, Sendable, Codable {
    public var cols: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(cols: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.cols = cols
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public enum TransportEvent: Sendable {
    /// Raw bytes from the remote side, to be fed to the terminal emulator unmodified.
    case output(Data)
    /// The link's health changed. Only carriers that can outlive a dead network (mosh)
    /// send this; an SSH session just closes. Never sent after `.closed`.
    case connectivity(Connectivity)
    /// The session ended. `nil` error = clean exit (remote shell exited / user closed).
    case closed(Error?)
}

public enum Connectivity: Equatable, Sendable {
    /// We are hearing from the server.
    case live
    /// Nothing heard from the server since this time; the session is still open and
    /// will resume by itself if the network comes back.
    case stalled(since: Date)
}

/// A live terminal session, whatever carries it (SSH now, mosh later, a scripted
/// loopback in tests and previews). The UI only ever talks to this.
///
/// Rules every implementation follows:
/// - `events` is a single-consumer stream. It yields `.output` in order and ends
///   with exactly one `.closed`, after which it finishes.
/// - `send` / `resize` after close throw `TransportError.closed`.
/// - `close()` is idempotent.
public protocol TerminalTransport: AnyObject, Sendable {
    var events: AsyncStream<TransportEvent> { get }
    /// Bytes typed by the user (already encoded by the terminal emulator).
    func send(_ bytes: Data) async throws
    func resize(_ size: TerminalSize) async throws
    func close() async
}

public enum TransportError: Error, Equatable, Sendable {
    case closed
    case connectFailed(String)
    /// An established session dropped (network change, timeout, server went away).
    case connectionLost(String)
    case authFailed(String)
    /// The server's host key didn't match the one we trusted before.
    case hostKeyMismatch(expected: String, got: String)
    /// The user (or policy) declined an unknown host key.
    case hostKeyRejected
}
