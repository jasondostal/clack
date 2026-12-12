import Foundation
import ClackSSH
import ClackTransport

/// The byte pipe an SFTP session runs over: an SSH `sftp` subsystem channel in the
/// app, an in-memory server in tests.
///
/// - `send` queues bytes in call order and must not call back into `onData`/`onClose`
///   synchronously (the client calls it while holding its lock).
/// - `onClose` is called once when the pipe is gone (nil = orderly or our `close()`).
public protocol SFTPByteChannel: AnyObject, Sendable {
    func start(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void)
    func send(_ data: Data)
    func close()
}

extension SSHSubsystem: SFTPByteChannel {}

/// Tunables for transfers.
public struct SFTPTransferOptions: Sendable, Equatable {
    /// Bytes per READ/WRITE request. 32 KiB is what every server accepts.
    public var chunkSize: Int
    /// Requests in flight at once per transfer (the pipelining window). 32 x 32 KiB keeps
    /// 1 MiB in flight: enough to fill a link with a few hundred ms of round trip.
    public var window: Int

    public init(chunkSize: Int = 32 * 1024, window: Int = 32) {
        self.chunkSize = max(1, chunkSize)
        self.window = max(1, window)
    }

    public static let `default` = SFTPTransferOptions()
}

/// An SFTP version 3 client (draft-ietf-secsh-filexfer-02).
///
/// Every call is one or more requests with their own ids; responses are matched by
/// id, so calls from many tasks can run at once over the one channel. Cancelling the
/// calling task abandons its outstanding requests (late replies are dropped) and,
/// for transfers, closes the remote handle. When the channel drops, everything
/// pending fails with `SFTPError.connectionLost` and later calls fail at once.
public final class SFTPClient: RemoteFileSystem, @unchecked Sendable {
    public let serverVersion: UInt32
    /// Extensions from the server's VERSION packet (name → data), e.g. "posix-rename@openssh.com".
    public let extensions: [String: Data]
    public var transferOptions: SFTPTransferOptions

    private let channel: SFTPByteChannel
    private let state: ClientState

    // MARK: Connecting

    /// Logs in over SSH (same host key and auth handling as a terminal session) and
    /// starts the `sftp` subsystem.
    public static func connect(
        host: HostProfile,
        credential: Credential,
        knownHostKey: HostKey?,
        validateHostKey: @escaping HostKeyValidator,
        options: SSHOptions = SSHOptions(environment: [:]),
        transferOptions: SFTPTransferOptions = .default
    ) async throws -> SFTPClient {
        let subsystem = try await SSHSubsystem.open(
            host: host, credential: credential, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey, subsystem: "sftp", options: options
        )
        do {
            return try await start(over: subsystem, transferOptions: transferOptions)
        } catch {
            subsystem.close()
            throw error
        }
    }

    /// Runs the INIT/VERSION exchange over an already open channel.
    public static func start(over channel: SFTPByteChannel, transferOptions: SFTPTransferOptions = .default) async throws -> SFTPClient {
        let state = ClientState()
        channel.start(
            onData: { [weak state] data in state?.received(data, channel: channel) },
            onClose: { [weak state] error in state?.channelClosed(error) }
        )
        let (version, extensions) = try await withTaskCancellationHandler {
            try await state.handshake(channel: channel)
        } onCancel: {
            channel.close()
        }
        guard version >= 3 else {
            channel.close()
            throw SFTPError.protocolViolation("the server speaks SFTP version \(version); version 3 is needed")
        }
        return SFTPClient(channel: channel, state: state, version: version, extensions: extensions, transferOptions: transferOptions)
    }

    private init(channel: SFTPByteChannel, state: ClientState, version: UInt32, extensions: [String: Data],
                 transferOptions: SFTPTransferOptions) {
        self.channel = channel
        self.state = state
        self.serverVersion = version
        self.extensions = extensions
        self.transferOptions = transferOptions
    }

    deinit {
        state.shutDown(.closed)
        channel.close()
    }

    public func close() async {
        state.shutDown(.closed)
        channel.close()
    }

    /// Whether the server offers posix-rename@openssh.com (rename over an existing file).
    public var supportsPosixRename: Bool { extensions["posix-rename@openssh.com"] != nil }

    /// False once the channel is gone or `close()` was called.
    public var isOpen: Bool { state.isOpen }

    // Test hooks.
    /// Handles opened and not yet closed.
    var openHandleCount: Int { state.openHandles }
    /// The most requests that were waiting for a reply at once.
    var peakOutstanding: Int { state.peakOutstanding }
    var outstanding: Int { state.outstandingCount }

    // MARK: Requests

    /// Sends `request` and waits for its reply. `cancellable: false` keeps waiting even if
    /// the task is cancelled (used for CLOSE after a cancelled transfer).
    func send(_ request: SFTPRequest, cancellable: Bool = true) async throws -> SFTPResponse {
        let state = self.state, channel = self.channel
        let ticket = state.ticket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.enqueue(request, id: ticket, cancellable: cancellable, continuation: continuation, channel: channel)
            }
        } onCancel: {
            if cancellable { state.cancel(ticket) }
        }
    }

    private func expectStatusOK(_ response: SFTPResponse, path: String?) throws {
        guard case .status(_, let code, let message) = response else {
            throw SFTPError.protocolViolation("expected a status reply")
        }
        guard code == SFTPStatusCode.ok.rawValue else {
            throw SFTPError.fromStatus(code: code, message: message, path: path)
        }
    }

    private func unexpected(_ response: SFTPResponse, path: String?, wanted: String) -> Error {
        if case .status(_, let code, let message) = response {
            return SFTPError.fromStatus(code: code, message: message, path: path)
        }
        return SFTPError.protocolViolation("expected \(wanted)")
    }

    private func simple(_ request: SFTPRequest, path: String?) async throws {
        try expectStatusOK(try await send(request), path: path)
    }

    private func attributes(_ request: SFTPRequest, path: String?) async throws -> SFTPAttributes {
        let response = try await send(request)
        guard case .attrs(_, let attrs) = response else { throw unexpected(response, path: path, wanted: "attributes") }
        return attrs
    }

    private func singleName(_ request: SFTPRequest, path: String) async throws -> String {
        let response = try await send(request)
        guard case .name(_, let names) = response else { throw unexpected(response, path: path, wanted: "a name") }
        guard let first = names.first else { throw SFTPError.protocolViolation("empty name reply") }
        return first.filename
    }

    // MARK: Handles

    func openHandle(_ path: String, flags: SFTPOpenFlags, attributes: SFTPAttributes = SFTPAttributes()) async throws -> Data {
        let response = try await send(.open(path: path, flags: flags, attributes: attributes))
        guard case .handle(_, let handle) = response else { throw unexpected(response, path: path, wanted: "a handle") }
        state.handleOpened(handle)
        return handle
    }

    func openDirectory(_ path: String) async throws -> Data {
        let response = try await send(.opendir(path: path))
        guard case .handle(_, let handle) = response else { throw unexpected(response, path: path, wanted: "a handle") }
        state.handleOpened(handle)
        return handle
    }

    /// Closes a handle even from a cancelled task; reports the server's status.
    func closeHandle(_ handle: Data, path: String?) async throws {
        state.handleClosed(handle)
        try expectStatusOK(try await send(.close(handle: handle), cancellable: false), path: path)
    }

    /// For cleanup after another error: closes and ignores how that went.
    private func closeQuietly(_ handle: Data) async {
        try? await closeHandle(handle, path: nil)
    }

    // MARK: RemoteFileSystem

    public func realPath(_ path: String) async throws -> String {
        try await singleName(.realpath(path: path), path: path)
    }

    public func list(_ path: String) async throws -> [RemoteFileEntry] {
        let handle = try await openDirectory(path)
        var entries: [RemoteFileEntry] = []
        do {
            readLoop: while true {
                let response = try await send(.readdir(handle: handle))
                switch response {
                case .name(_, let names):
                    for name in names where name.filename != "." && name.filename != ".." {
                        entries.append(Self.entry(name, in: path))
                    }
                case .status(_, let code, _) where code == SFTPStatusCode.eof.rawValue:
                    break readLoop
                default:
                    throw unexpected(response, path: path, wanted: "directory entries")
                }
            }
        } catch {
            await closeQuietly(handle)
            throw error
        }
        try await closeHandle(handle, path: path)
        return entries
    }

    static func entry(_ name: SFTPName, in directory: String) -> RemoteFileEntry {
        let attrs = name.attributes
        return RemoteFileEntry(
            name: name.filename,
            path: RemotePath.join(directory, name.filename),
            kind: attrs.kind ?? .other,
            size: attrs.size,
            modified: attrs.modified,
            permissions: attrs.permissions.map { $0 & 0o7777 }
        )
    }

    public func stat(_ path: String) async throws -> SFTPAttributes {
        try await attributes(.stat(path: path), path: path)
    }

    public func lstat(_ path: String) async throws -> SFTPAttributes {
        try await attributes(.lstat(path: path), path: path)
    }

    public func makeDirectory(_ path: String) async throws {
        try await simple(.mkdir(path: path, attributes: SFTPAttributes()), path: path)
    }

    public func removeDirectory(_ path: String) async throws {
        try await simple(.rmdir(path: path), path: path)
    }

    public func removeFile(_ path: String) async throws {
        try await simple(.remove(path: path), path: path)
    }

    public func rename(_ oldPath: String, to newPath: String) async throws {
        let request: SFTPRequest = supportsPosixRename ? .posixRename(from: oldPath, to: newPath)
                                                       : .rename(from: oldPath, to: newPath)
        try await simple(request, path: oldPath)
    }

    public func setPermissions(_ path: String, _ permissions: UInt32) async throws {
        try await simple(.setstat(path: path, attributes: SFTPAttributes(permissions: permissions & 0o7777)), path: path)
    }

    public func readLink(_ path: String) async throws -> String {
        try await singleName(.readlink(path: path), path: path)
    }

    // MARK: Transfers

    private enum ReadResult: Sendable {
        case data(offset: UInt64, requested: UInt32, Data)
        case eof(offset: UInt64)
    }

    @discardableResult
    public func download(_ remotePath: String, to localURL: URL, progress: TransferProgressHandler? = nil) async throws -> UInt64 {
        let options = transferOptions
        let handle = try await openHandle(remotePath, flags: .read)
        var file: FileHandle?
        var created = false
        do {
            // The size is only for progress: reading goes on until EOF either way.
            let total = (try? await attributes(.fstat(handle: handle), path: remotePath))?.size
            try Task.checkCancellation()
            guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
                throw SFTPError.localFile("Couldn't create \(localURL.lastPathComponent) on this device.")
            }
            created = true
            let output = try FileHandle(forWritingTo: localURL)
            file = output
            progress?(TransferProgress(completed: 0, total: total))
            let completed = try await pipelineReads(handle: handle, path: remotePath, options: options) { offset, data in
                do {
                    try output.seek(toOffset: offset)
                    try output.write(contentsOf: data)
                } catch {
                    throw SFTPError.localFile("Couldn't write \(localURL.lastPathComponent): \(error.localizedDescription)")
                }
            } progress: { done in
                progress?(TransferProgress(completed: done, total: total))
            }
            try output.close()
            file = nil
            try await closeHandle(handle, path: remotePath)
            return completed
        } catch {
            try? file?.close()
            if created { try? FileManager.default.removeItem(at: localURL) }
            await closeQuietly(handle)
            throw error
        }
    }

    /// Keeps up to `window` READs in flight; hands each chunk to `write` at its offset.
    /// A short read re-requests the rest of its range. Returns the bytes received.
    private func pipelineReads(
        handle: Data, path: String, options: SFTPTransferOptions,
        write: (UInt64, Data) throws -> Void, progress: (UInt64) -> Void
    ) async throws -> UInt64 {
        let chunk = UInt32(options.chunkSize)
        return try await withThrowingTaskGroup(of: ReadResult.self) { group in
            var nextOffset: UInt64 = 0
            var reachedEOF = false
            var inFlight = 0
            var completed: UInt64 = 0

            func launch(_ offset: UInt64, _ length: UInt32) {
                inFlight += 1
                group.addTask { [self] in
                    let response = try await send(.read(handle: handle, offset: offset, length: length))
                    switch response {
                    case .data(_, let data):
                        guard data.count <= Int(length) else {
                            throw SFTPError.protocolViolation("the server sent more data than asked for")
                        }
                        return .data(offset: offset, requested: length, data)
                    case .status(_, let code, _) where code == SFTPStatusCode.eof.rawValue:
                        return .eof(offset: offset)
                    default:
                        throw unexpected(response, path: path, wanted: "file data")
                    }
                }
            }

            while inFlight < options.window {
                launch(nextOffset, chunk)
                nextOffset += UInt64(chunk)
            }
            while let result = try await group.next() {
                inFlight -= 1
                switch result {
                case .eof:
                    reachedEOF = true
                case .data(let offset, let requested, let data):
                    if data.isEmpty {
                        // Zero bytes without EOF would loop forever; treat as the end.
                        reachedEOF = true
                        break
                    }
                    try write(offset, data)
                    completed += UInt64(data.count)
                    progress(completed)
                    if data.count < Int(requested) {
                        launch(offset + UInt64(data.count), requested - UInt32(data.count))
                    }
                }
                while !reachedEOF && inFlight < options.window {
                    try Task.checkCancellation()
                    launch(nextOffset, chunk)
                    nextOffset += UInt64(chunk)
                }
            }
            return completed
        }
    }

    @discardableResult
    public func upload(from localURL: URL, to remotePath: String, progress: TransferProgressHandler? = nil) async throws -> UInt64 {
        try await writeFile(from: localURL, to: remotePath, exclusive: false, permissions: nil, progress: progress)
    }

    public func uploadNew(from localURL: URL, to path: String, permissions: UInt32?,
                          progress: TransferProgressHandler?) async throws -> UInt64 {
        try await writeFile(from: localURL, to: path, exclusive: true, permissions: permissions, progress: progress)
    }

    private func writeFile(from localURL: URL, to remotePath: String, exclusive: Bool,
                           permissions: UInt32?, progress: TransferProgressHandler?) async throws -> UInt64 {
        let options = transferOptions
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.localFile("Couldn't read \(localURL.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value

        let flags: SFTPOpenFlags = exclusive ? [.write, .create, .exclusive] : [.write, .create, .truncate]
        let handle = try await openHandle(remotePath, flags: flags, attributes: SFTPAttributes(permissions: permissions))
        do {
            progress?(TransferProgress(completed: 0, total: total))
            let sent = try await withThrowingTaskGroup(of: UInt64.self) { group in
                var offset: UInt64 = 0
                var inFlight = 0
                var localEOF = false
                var acknowledged: UInt64 = 0

                func fill() throws {
                    while !localEOF && inFlight < options.window {
                        try Task.checkCancellation()
                        let data: Data
                        do {
                            data = try input.read(upToCount: options.chunkSize) ?? Data()
                        } catch {
                            throw SFTPError.localFile("Couldn't read \(localURL.lastPathComponent): \(error.localizedDescription)")
                        }
                        if data.isEmpty { localEOF = true; break }
                        let at = offset
                        offset += UInt64(data.count)
                        inFlight += 1
                        group.addTask { [self] in
                            try expectStatusOK(try await send(.write(handle: handle, offset: at, data: data)), path: remotePath)
                            return UInt64(data.count)
                        }
                    }
                }

                try fill()
                while let count = try await group.next() {
                    inFlight -= 1
                    acknowledged += count
                    progress?(TransferProgress(completed: acknowledged, total: total))
                    try fill()
                }
                return acknowledged
            }
            try await closeHandle(handle, path: remotePath)
            return sent
        } catch {
            await closeQuietly(handle)
            if exclusive { await Task { try? await self.removeFile(remotePath) }.value }
            throw error
        }
    }
}

// MARK: - Shared state

/// Everything the event-loop callbacks and the calling tasks share. Lock-protected;
/// continuations are always resumed outside the lock.
final class ClientState: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32 = 1
    private var pending: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
    private var versionWaiter: CheckedContinuation<(UInt32, [String: Data]), Error>?
    private var framer = SFTPFramer()
    private var failure: SFTPError?
    private var handles: [Data: Int] = [:]
    private(set) var peakOutstandingValue = 0

    var isOpen: Bool { lock.withLock { failure == nil } }
    var openHandles: Int { lock.withLock { handles.values.reduce(0, +) } }
    var peakOutstanding: Int { lock.withLock { peakOutstandingValue } }
    var outstandingCount: Int { lock.withLock { pending.count } }

    func ticket() -> UInt32 {
        lock.withLock {
            let id = nextID
            nextID = nextID == UInt32.max ? 1 : nextID + 1
            return id
        }
    }

    func handshake(channel: SFTPByteChannel) async throws -> (UInt32, [String: Data]) {
        try await withCheckedThrowingContinuation { continuation in
            let failed: SFTPError? = lock.withLock {
                if let failure { return failure }
                versionWaiter = continuation
                channel.send(SFTPRequest.initialize(version: 3).encode(id: 0))
                return nil
            }
            if let failed { continuation.resume(throwing: failed) }
        }
    }

    func enqueue(_ request: SFTPRequest, id: UInt32, cancellable: Bool,
                 continuation: CheckedContinuation<SFTPResponse, Error>, channel: SFTPByteChannel) {
        let refusal: Error? = lock.withLock {
            if let failure { return failure }
            if cancellable && Task.isCancelled { return CancellationError() }
            pending[id] = continuation
            peakOutstandingValue = max(peakOutstandingValue, pending.count)
            // Sent while holding the lock so packets go out in id order.
            channel.send(request.encode(id: id))
            return nil
        }
        if let refusal { continuation.resume(throwing: refusal) }
    }

    func cancel(_ id: UInt32) {
        let continuation = lock.withLock { pending.removeValue(forKey: id) }
        continuation?.resume(throwing: CancellationError())
    }

    func handleOpened(_ handle: Data) {
        lock.withLock { handles[handle, default: 0] += 1 }
    }

    func handleClosed(_ handle: Data) {
        lock.withLock {
            guard let count = handles[handle] else { return }
            if count <= 1 { handles.removeValue(forKey: handle) } else { handles[handle] = count - 1 }
        }
    }

    /// Bytes from the server: frame, decode, and hand each reply to its waiter.
    func received(_ data: Data, channel: SFTPByteChannel) {
        var ready: [(CheckedContinuation<SFTPResponse, Error>, SFTPResponse)] = []
        var version: (CheckedContinuation<(UInt32, [String: Data]), Error>, UInt32, [String: Data])?
        var violation: SFTPError?
        lock.withLock {
            guard failure == nil else { return }
            framer.append(data)
            do {
                while let body = try framer.next() {
                    let response = try SFTPResponse.decode(body)
                    if case .version(let number, let extensions) = response {
                        guard let waiter = versionWaiter else { throw SFTPError.protocolViolation("unexpected VERSION") }
                        versionWaiter = nil
                        version = (waiter, number, extensions)
                        continue
                    }
                    // A reply to an abandoned (cancelled) request has no waiter: dropped.
                    if let id = response.id, let waiter = pending.removeValue(forKey: id) {
                        ready.append((waiter, response))
                    }
                }
            } catch let error as SFTPError {
                violation = error
            } catch {
                violation = .protocolViolation("\(error)")
            }
        }
        if let (waiter, number, extensions) = version { waiter.resume(returning: (number, extensions)) }
        for (waiter, response) in ready { waiter.resume(returning: response) }
        if let violation {
            shutDown(violation)
            channel.close()
        }
    }

    func channelClosed(_ error: Error?) {
        let reason: String
        if let error = error as? TransportError {
            switch error {
            case .connectionLost(let message), .connectFailed(let message), .authFailed(let message): reason = message
            default: reason = "\(error)"
            }
        } else if let error {
            reason = "\(error)"
        } else {
            reason = "The server ended the file session."
        }
        shutDown(.connectionLost(reason))
    }

    /// Fails everything waiting and refuses new requests. The first reason sticks.
    func shutDown(_ reason: SFTPError) {
        let (waiters, version): ([CheckedContinuation<SFTPResponse, Error>], CheckedContinuation<(UInt32, [String: Data]), Error>?) = lock.withLock {
            if failure == nil { failure = reason }
            let waiters = Array(pending.values)
            pending.removeAll()
            let version = versionWaiter
            versionWaiter = nil
            return (waiters, version)
        }
        let error = lock.withLock { failure ?? reason }
        version?.resume(throwing: error)
        waiters.forEach { $0.resume(throwing: error) }
    }
}
