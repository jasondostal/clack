import ClackSSH
import ClackTransport
import Foundation

/// Rex owns the remote PTY. Ending a Clack session only detaches its client.
public actor RexTransport: TerminalTransport {
    public nonisolated let events: AsyncStream<TransportEvent>
    /// Server reports for this pane only. A nil value clears the previous report.
    public nonisolated var statusUpdates: AsyncStream<RexProgramStatus?> { control.statusUpdates }
    /// The pane as it appeared on attach. Its session and block IDs stay
    /// fixed for this connection, even if the user renames it.
    public nonisolated let pane: RexPane
    private let sink: AsyncStream<TransportEvent>.Continuation
    private let control: RexControl
    private var size: TerminalSize
    private var closed = false
    private var buffered = Data()
    private var writing: Task<Void, Never>?
    private var closing = false

    private init(pane: RexPane, control: RexControl, size: TerminalSize) {
        // The first two events are the reset and the bounded snapshot.
        // Live chunks are at most 16 KiB. Reserve one slot for .closed so
        // a slow consumer sees an explicit error, never a silent screen gap.
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1027))
        self.control = control
        self.pane = pane
        self.size = size
    }

    public static func connect(host: HostProfile, credential: Credential, size: TerminalSize,
                               knownHostKey: HostKey?, validateHostKey: @escaping HostKeyValidator,
                               select: @escaping RexSelector) async throws -> RexTransport {
        let ssh = try await SSHExecConnection(host: host, credential: credential, knownHostKey: knownHostKey,
                                              validateHostKey: validateHostKey)
        return try await withTaskCancellationHandler {
            do {
                let control = try await timed(ssh) {
                    let socket = try await RexSocket(ssh, .control)
                    let control = RexControl(connection: ssh, socket: socket)
                    try await control.start()
                    return control
                }
                // A human may spend as long as they like choosing a pane.
                let pane = try await control.select(select)
                try await control.resize(pane, to: size)
                return try await timed(ssh) {
                    let socket = try await RexSocket(ssh, .terminal)
                    let ticket = try await control.ticket(pane)
                    try await socket.send(Data([1]) + ticket)
                    var messages = socket.messages.makeAsyncIterator()
                    guard let hello = try await messages.next(), hello.count == 32, hello.first == 0x81 else {
                        throw TransportError.connectFailed("Rex refused the terminal data connection.")
                    }
                    let nonce = hello.suffix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    var decoder = RexSnapshot()
                    while let data = try await messages.next() {
                        guard let (screen, live) = try decoder.append(data) else { continue }
                        try Task.checkCancellation()
                        let transport = RexTransport(pane: pane, control: control, size: size)
                        // SwiftTerm replaces its parser during RIS. Feed separately
                        // so a trailing, partial escape survives into the next call.
                        transport.sink.yield(.output(Data("\u{1b}c\u{1b}[3J".utf8)))
                        transport.sink.yield(.output(screen))
                        Task { [weak transport, messages] in
                            var source = messages
                            var output = RexOutput(nonce: nonce)
                            do {
                                var next: Data? = live
                                while let bytes = next {
                                    guard transport != nil else {
                                        await control.detach(pane)
                                        return
                                    }
                                    let filtered = try output.filter(bytes)
                                    if !filtered.isEmpty { await transport?.receive(filtered) }
                                    next = try await source.next()
                                }
                                await transport?.finish(control.endReason(nil))
                            } catch {
                                await transport?.finish(control.endReason(error))
                            }
                        }
                        return transport
                    }
                    throw TransportError.connectFailed("Rex closed before sending the screen.")
                }
            } catch {
                ssh.close()
                throw error
            }
        } onCancel: { ssh.close() }
    }

    private static func timed<T>(_ ssh: SSHExecConnection, _ operation: () async throws -> T) async throws -> T {
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            ssh.close()
        }
        defer { timeout.cancel() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func receive(_ data: Data) {
        guard !closed else { return }
        do { try Self.deliver(data, into: sink) }
        catch { finish(error) }
    }

    static func deliver(_ data: Data, into sink: AsyncStream<TransportEvent>.Continuation) throws {
        var rest = data[...]
        while !rest.isEmpty {
            let part = rest.prefix(16 * 1024)
            // Copy slices so a queued tail can't keep an entire 4 MiB frame.
            let bytes = part.count == data.count ? data : Data(part)
            guard case .enqueued(let remaining) = sink.yield(.output(bytes)), remaining > 1 else {
                throw TransportError.connectionLost("Rex output overflowed. Reconnect to refresh the screen.")
            }
            rest = rest.dropFirst(part.count)
        }
    }

    /// Keep accepting keystrokes during a round trip, batching the next write.
    /// Always check the byte count and never replay unacknowledged input.
    public func send(_ bytes: Data) async throws {
        guard !closed, !closing else { throw TransportError.closed }
        guard !bytes.isEmpty else { return }
        guard buffered.count + bytes.count <= 4 * 1024 * 1024 else {
            let error = TransportError.connectionLost("Too much Rex input was waiting to send.")
            finish(error)
            throw error
        }
        buffered.append(bytes)
        if writing == nil { writing = Task { await flush() } }
    }

    private func flush() async {
        defer { writing = nil }
        do {
            while !buffered.isEmpty && !closed {
                guard let text = try Self.nextInput(&buffered) else { return }
                try await control.write(pane, text: text)
            }
        } catch { finish(error) }
    }

    /// Rex write accepts a JSON string. Keep an incomplete final scalar until
    /// the following keystroke or paste chunk, even at our 32 KiB RPC boundary.
    static func nextInput(_ bytes: inout Data) throws -> String? {
        let chunk = bytes.prefix(32768)
        guard !chunk.isEmpty else { return nil }
        var end = chunk.endIndex
        if let lead = chunk.suffix(4).lastIndex(where: { $0 & 0xc0 != 0x80 }) {
            let width: Int
            switch chunk[lead] {
            case 0xc2...0xdf: width = 2
            case 0xe0...0xef: width = 3
            case 0xf0...0xf4: width = 4
            default: width = 1
            }
            if lead + width > end { end = lead }
        }
        guard end != chunk.startIndex else { return nil }
        guard let text = String(data: chunk[..<end], encoding: .utf8) else {
            throw TransportError.connectionLost("Rex requires UTF-8 terminal input.")
        }
        bytes.removeSubrange(..<end)
        return text
    }

    /// Best effort, in parallel with SFTP login. A slow or older server
    /// shouldn't hold up Files. Late replies are discarded by the control socket.
    public func workingDirectory() async -> String? {
        guard !closed, !closing else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            group.addTask { [control, pane] in await control.workingDirectory(pane) }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Relabel the open block on the server. Return the acknowledged name
    /// so the session bar and switcher can update together.
    public func renamePane(to name: String) async throws -> RexPane {
        guard !closed, !closing else { throw TransportError.closed }
        return try await control.rename(pane, to: name)
    }

    public func resize(_ size: TerminalSize) async throws {
        guard !closed, !closing else { throw TransportError.closed }
        guard size.cols > 0, size.rows > 0, size.cols != self.size.cols || size.rows != self.size.rows else { return }
        self.size = size
        do { try await control.resize(pane, to: size) }
        catch { finish(error); throw error }
    }

    private func finish(_ error: Error?) {
        if end(error) { Task { [control, pane] in await control.detach(pane) } }
    }

    private func end(_ error: Error?) -> Bool {
        guard !closed else { return false }
        closed = true
        buffered = Data()
        sink.yield(.closed(error))
        sink.finish()
        return true
    }

    public func close() async {
        guard !closed, !closing else { return }
        // A typed Return can be queued behind a write still awaiting its
        // acknowledgement. Drain before a deliberate detach, never on loss.
        closing = true
        await writing?.value
        if end(nil) { await control.detach(pane) }
    }
}
