import Foundation
@testable import ClackSFTP

/// An in-memory SFTP v3 server behind an `SFTPByteChannel`, for testing the client
/// without a network. Decodes the client's requests with its own small reader (so
/// the client's encoder is checked against an independent decoder) and keeps a tree
/// of files in a dictionary.
///
/// Knobs make it misbehave the ways real servers and networks do: short reads,
/// replies out of order, replies held back, a dropped connection.
final class FakeSFTPServer: SFTPByteChannel, @unchecked Sendable {
    struct Node {
        var kind: RemoteFileKind
        var data = Data()
        var permissions: UInt32
        var mtime: UInt32 = 1_700_000_000
        var target: String? = nil
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "fake-sftp-server")
    private var onData: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var inbound = Data()
    private var closed = false

    // State.
    var nodes: [String: Node] = ["/": Node(kind: .directory, permissions: 0o755),
                                 "/home": Node(kind: .directory, permissions: 0o755),
                                 "/home/me": Node(kind: .directory, permissions: 0o755)]
    var home = "/home/me"
    var extensions: [String: Data] = ["posix-rename@openssh.com": Data("1".utf8)]
    private var handles: [Data: (path: String, isDirectory: Bool, cursor: Int)] = [:]
    private var nextHandle = 0

    // Knobs.
    /// READ replies carry at most this many bytes.
    var maxReadReply: Int?
    /// NAME replies from READDIR carry at most this many entries.
    var readdirBatch = 2
    /// Replies are collected and sent in reverse order, this many at a time.
    var reverseBatch: Int?
    private var reverseHeld: [Data] = []
    /// Once this many READ/WRITE requests have been answered, hold every further reply
    /// (they stay unanswered, like a stalled link) until `release()`.
    var holdAfterTransferRequests: Int?
    private var transferRequestsAnswered = 0
    private var held: [Data] = []
    /// Close the channel (as a network drop) instead of answering request number N (1-based).
    var dropAtRequest: Int?

    // What the client did.
    private(set) var requestTypes: [UInt8] = []
    private(set) var closedHandles: [Data] = []
    private(set) var renameKinds: [String] = []

    init(files: [String: Data] = [:]) {
        for (path, data) in files { nodes[path] = Node(kind: .file, data: data, permissions: 0o644) }
    }

    func withState<T>(_ body: (FakeSFTPServer) -> T) -> T { lock.withLock { body(self) } }

    var openHandles: Int { lock.withLock { handles.count } }
    func file(_ path: String) -> Data? { lock.withLock { nodes[path]?.data } }
    func types() -> [UInt8] { lock.withLock { requestTypes } }
    func closes() -> [Data] { lock.withLock { closedHandles } }

    // MARK: SFTPByteChannel

    func start(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        lock.withLock {
            self.onData = onData
            self.onClose = onClose
        }
    }

    func send(_ data: Data) {
        queue.async { self.ingest(data) }
    }

    func close() {
        queue.async { self.finish(nil) }
    }

    /// Simulates the network dropping.
    func drop() {
        queue.async { self.finish(NSError(domain: "fake", code: 1, userInfo: [NSLocalizedDescriptionKey: "network went away"])) }
    }

    /// Sends every held reply.
    func release() {
        queue.async {
            let replies: [Data] = self.lock.withLock {
                self.holdAfterTransferRequests = nil
                defer { self.held.removeAll() }
                return self.held
            }
            replies.forEach(self.deliver)
        }
    }

    private func finish(_ error: Error?) {
        let callback: (@Sendable (Error?) -> Void)? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return onClose
        }
        callback?(error)
    }

    private func deliver(_ data: Data) {
        let callback: (@Sendable (Data) -> Void)? = lock.withLock { closed ? nil : onData }
        // Split into odd pieces so the client's framing is exercised.
        var rest = data[...]
        while !rest.isEmpty {
            let piece = rest.prefix(7001)
            callback?(Data(piece))
            rest = rest.dropFirst(piece.count)
        }
    }

    // MARK: Requests

    private func ingest(_ data: Data) {
        inbound.append(data)
        while inbound.count >= 4 {
            let length = inbound.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard inbound.count >= 4 + length else { return }
            let body = Data(inbound.dropFirst(4).prefix(length))
            inbound = Data(inbound.dropFirst(4 + length))
            handle(body)
        }
    }

    private func handle(_ body: Data) {
        var r = Reader(body)
        let type = r.u8()
        let (reply, isTransfer, dropNow): (Data?, Bool, Bool) = lock.withLock {
            requestTypes.append(type)
            if let dropAtRequest, requestTypes.count >= dropAtRequest { return (nil, false, true) }
            let reply = respond(type: type, &r)
            return (reply, type == SFTPPacketType.read.rawValue || type == SFTPPacketType.write.rawValue, false)
        }
        if dropNow {
            finish(NSError(domain: "fake", code: 2, userInfo: [NSLocalizedDescriptionKey: "dropped"]))
            return
        }
        guard let reply else { return }
        // Transfer replies past the limit are held (a stalled link). Anything else
        // first lets the held ones out, in order, as a server catching up would.
        let (hold, flushFirst): (Bool, [Data]) = lock.withLock {
            guard isTransfer else {
                defer { held.removeAll() }
                return (false, held)
            }
            if let limit = holdAfterTransferRequests, transferRequestsAnswered >= limit { return (true, []) }
            transferRequestsAnswered += 1
            return (false, [])
        }
        flushFirst.forEach(deliver)
        if hold {
            lock.withLock { held.append(reply) }
            return
        }
        if let batch = lock.withLock({ reverseBatch }) {
            let flush: [Data]? = lock.withLock {
                reverseHeld.append(reply)
                guard reverseHeld.count >= batch else { return nil }
                defer { reverseHeld.removeAll() }
                return reverseHeld.reversed()
            }
            flush?.forEach(deliver)
            // A lone straggler (e.g. the last reply) must not wait forever.
            queue.asyncAfter(deadline: .now() + 0.05) {
                let rest: [Data] = self.lock.withLock { defer { self.reverseHeld.removeAll() }; return self.reverseHeld.reversed() }
                rest.forEach(self.deliver)
            }
            return
        }
        deliver(reply)
    }

    private func status(_ id: UInt32, _ code: SFTPStatusCode, _ message: String = "") -> Data {
        SFTPResponse.status(id: id, code: code.rawValue, message: message).encode()
    }

    private func attrs(_ node: Node) -> SFTPAttributes {
        let type: UInt32
        switch node.kind {
        case .file: type = 0o100000
        case .directory: type = 0o040000
        case .symlink: type = 0o120000
        case .other: type = 0o010000
        }
        return SFTPAttributes(size: UInt64(node.data.count), uid: 1000, gid: 1000, permissions: type | node.permissions,
                              accessTime: node.mtime, modifyTime: node.mtime)
    }

    private func newHandle(_ path: String, directory: Bool) -> Data {
        nextHandle += 1
        let handle = Data("h\(nextHandle)".utf8)
        handles[handle] = (path, directory, 0)
        return handle
    }

    private func parent(_ path: String) -> String { RemotePath.parent(of: path) }

    /// Runs one request against the tree. Called with the lock held.
    private func respond(type: UInt8, _ r: inout Reader) -> Data? {
        if type == SFTPPacketType.initialize.rawValue {
            _ = r.u32()
            return SFTPResponse.version(3, extensions: extensions).encode()
        }
        let id = r.u32()
        guard let kind = SFTPPacketType(rawValue: type) else { return status(id, .opUnsupported) }
        switch kind {
        case .realpath:
            let path = r.string()
            let resolved = path == "." || path.isEmpty ? home : path
            return SFTPResponse.name(id: id, [SFTPName(filename: resolved, longname: resolved, attributes: SFTPAttributes())]).encode()
        case .stat, .lstat:
            let path = r.string()
            guard var node = nodes[path] else { return status(id, .noSuchFile, "No such file") }
            if kind == .stat, node.kind == .symlink, let target = node.target, let resolved = nodes[target] { node = resolved }
            return SFTPResponse.attrs(id: id, attrs(node)).encode()
        case .fstat:
            let handle = r.bytes()
            guard let open = handles[handle], let node = nodes[open.path] else { return status(id, .failure, "bad handle") }
            return SFTPResponse.attrs(id: id, attrs(node)).encode()
        case .opendir:
            let path = r.string()
            guard let node = nodes[path] else { return status(id, .noSuchFile, "No such file") }
            guard node.kind == .directory else { return status(id, .failure, "Not a directory") }
            if node.permissions & 0o400 == 0 { return status(id, .permissionDenied, "Permission denied") }
            return SFTPResponse.handle(id: id, newHandle(path, directory: true)).encode()
        case .readdir:
            let handle = r.bytes()
            guard let open = handles[handle], open.isDirectory else { return status(id, .failure, "bad handle") }
            var names = [SFTPName(filename: ".", longname: ".", attributes: attrs(nodes[open.path]!)),
                         SFTPName(filename: "..", longname: "..", attributes: attrs(nodes[open.path]!))]
            for (path, node) in nodes.sorted(by: { $0.key < $1.key }) where path != open.path && parent(path) == open.path {
                names.append(SFTPName(filename: RemotePath.name(of: path), longname: "-", attributes: attrs(node)))
            }
            // Like a real server: several NAME replies of a few entries, then EOF.
            guard open.cursor < names.count else { return status(id, .eof) }
            let batch = Array(names[open.cursor..<min(names.count, open.cursor + max(1, readdirBatch))])
            handles[handle]?.cursor += batch.count
            return SFTPResponse.name(id: id, batch).encode()
        case .open:
            let path = r.string()
            let flags = SFTPOpenFlags(rawValue: r.u32())
            if flags.contains(.write) {
                guard let dir = nodes[parent(path)], dir.kind == .directory else { return status(id, .noSuchFile, "No such file") }
                if dir.permissions & 0o200 == 0 { return status(id, .permissionDenied, "Permission denied") }
                if nodes[path] == nil || flags.contains(.truncate) {
                    nodes[path] = Node(kind: .file, permissions: nodes[path]?.permissions ?? 0o644)
                }
            } else {
                guard let node = nodes[path] else { return status(id, .noSuchFile, "No such file") }
                guard node.kind == .file else { return status(id, .failure, "Not a file") }
            }
            return SFTPResponse.handle(id: id, newHandle(path, directory: false)).encode()
        case .close:
            let handle = r.bytes()
            closedHandles.append(handle)
            guard handles.removeValue(forKey: handle) != nil else { return status(id, .failure, "bad handle") }
            return status(id, .ok)
        case .read:
            let handle = r.bytes()
            let offset = Int(r.u64())
            var length = Int(r.u32())
            guard let open = handles[handle], let node = nodes[open.path] else { return status(id, .failure, "bad handle") }
            if offset >= node.data.count { return status(id, .eof) }
            if let maxReadReply { length = min(length, maxReadReply) }
            let end = min(node.data.count, offset + length)
            return SFTPResponse.data(id: id, node.data.subdata(in: offset..<end)).encode()
        case .write:
            let handle = r.bytes()
            let offset = Int(r.u64())
            let data = r.bytes()
            guard let open = handles[handle], var node = nodes[open.path] else { return status(id, .failure, "bad handle") }
            if node.data.count < offset { node.data.append(Data(count: offset - node.data.count)) }
            let end = offset + data.count
            if node.data.count < end { node.data.append(Data(count: end - node.data.count)) }
            node.data.replaceSubrange(offset..<end, with: data)
            nodes[open.path] = node
            return status(id, .ok)
        case .mkdir:
            let path = r.string()
            if nodes[path] != nil { return status(id, .failure, "File exists") }
            guard nodes[parent(path)]?.kind == .directory else { return status(id, .noSuchFile, "No such file") }
            nodes[path] = Node(kind: .directory, permissions: 0o755)
            return status(id, .ok)
        case .rmdir:
            let path = r.string()
            guard let node = nodes[path] else { return status(id, .noSuchFile, "No such file") }
            guard node.kind == .directory else { return status(id, .failure, "Not a directory") }
            if nodes.keys.contains(where: { $0 != path && parent($0) == path }) { return status(id, .failure, "Directory not empty") }
            nodes.removeValue(forKey: path)
            return status(id, .ok)
        case .remove:
            let path = r.string()
            guard let node = nodes[path] else { return status(id, .noSuchFile, "No such file") }
            guard node.kind != .directory else { return status(id, .failure, "Is a directory") }
            nodes.removeValue(forKey: path)
            return status(id, .ok)
        case .rename:
            renameKinds.append("rename")
            let from = r.string(), to = r.string()
            if nodes[to] != nil { return status(id, .failure, "File exists") }
            return move(id, from, to)
        case .extended:
            let name = r.string()
            guard name == "posix-rename@openssh.com", extensions[name] != nil else { return status(id, .opUnsupported) }
            renameKinds.append("posix-rename")
            return move(id, r.string(), r.string())
        case .setstat:
            let path = r.string()
            let flags = r.u32()
            guard nodes[path] != nil else { return status(id, .noSuchFile, "No such file") }
            if flags & 0x1 != 0 { _ = r.u64() }
            if flags & 0x2 != 0 { _ = r.u32(); _ = r.u32() }
            if flags & 0x4 != 0 { nodes[path]?.permissions = r.u32() & 0o7777 }
            return status(id, .ok)
        case .readlink:
            let path = r.string()
            guard let node = nodes[path], node.kind == .symlink, let target = node.target else { return status(id, .noSuchFile, "No such file") }
            return SFTPResponse.name(id: id, [SFTPName(filename: target, longname: target, attributes: SFTPAttributes())]).encode()
        default:
            return status(id, .opUnsupported)
        }
    }

    private func move(_ id: UInt32, _ from: String, _ to: String) -> Data {
        guard nodes[from] != nil else { return status(id, .noSuchFile, "No such file") }
        for (path, node) in nodes where path == from || path.hasPrefix(from + "/") {
            nodes.removeValue(forKey: path)
            nodes[to + path.dropFirst(from.count)] = node
        }
        return status(id, .ok)
    }

    /// Independent big-endian reader (not the client's).
    struct Reader {
        let data: [UInt8]
        var i = 0
        init(_ data: Data) { self.data = [UInt8](data) }
        mutating func u8() -> UInt8 { defer { i += 1 }; return data[i] }
        mutating func u32() -> UInt32 {
            defer { i += 4 }
            return UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
        }
        mutating func u64() -> UInt64 { UInt64(u32()) << 32 | UInt64(u32()) }
        mutating func bytes() -> Data {
            let n = Int(u32())
            defer { i += n }
            return Data(data[i..<(i + n)])
        }
        mutating func string() -> String { String(decoding: bytes(), as: UTF8.self) }
    }
}
