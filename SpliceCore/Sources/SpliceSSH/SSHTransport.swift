import Foundation
import SpliceTransport

// Lane A implements this. The signature below is the contract the app and CLI call.
public final class SSHTransport: TerminalTransport, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>

    /// Connects, authenticates, opens a PTY (TERM=xterm-256color) of `size`, and starts
    /// the login shell or `host.startupCommand`.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        size: TerminalSize,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator
    ) async throws -> SSHTransport {
        throw TransportError.connectFailed("not implemented")
    }

    private init() {
        self.events = AsyncStream { $0.finish() }
    }

    public func send(_ bytes: Data) async throws { throw TransportError.closed }
    public func resize(_ size: TerminalSize) async throws { throw TransportError.closed }
    public func close() async {}
}
