import Foundation

// SFTP version 3 wire format (draft-ietf-secsh-filexfer-02, which OpenSSH speaks).
// Every packet is `uint32 length, byte type, payload`; all integers big-endian,
// strings are `uint32 length + bytes`. Written from the draft, not from any
// implementation.

/// Packet type numbers.
enum SFTPPacketType: UInt8 {
    case initialize = 1
    case version = 2
    case open = 3
    case close = 4
    case read = 5
    case write = 6
    case lstat = 7
    case fstat = 8
    case setstat = 9
    case fsetstat = 10
    case opendir = 11
    case readdir = 12
    case remove = 13
    case mkdir = 14
    case rmdir = 15
    case realpath = 16
    case stat = 17
    case rename = 18
    case readlink = 19
    case symlink = 20
    case status = 101
    case handle = 102
    case data = 103
    case name = 104
    case attrs = 105
    case extended = 200
    case extendedReply = 201
}

/// SSH_FX_* status codes.
public enum SFTPStatusCode: UInt32, Sendable {
    case ok = 0
    case eof = 1
    case noSuchFile = 2
    case permissionDenied = 3
    case failure = 4
    case badMessage = 5
    case noConnection = 6
    case connectionLost = 7
    case opUnsupported = 8
}

/// SSH_FXF_* open flags.
public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let read = SFTPOpenFlags(rawValue: 0x01)
    public static let write = SFTPOpenFlags(rawValue: 0x02)
    public static let append = SFTPOpenFlags(rawValue: 0x04)
    public static let create = SFTPOpenFlags(rawValue: 0x08)
    public static let truncate = SFTPOpenFlags(rawValue: 0x10)
    public static let exclusive = SFTPOpenFlags(rawValue: 0x20)
}

/// File attributes (ATTRS). Every field is optional on the wire; nil = not sent.
public struct SFTPAttributes: Sendable, Equatable {
    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    /// Full st_mode: file type bits plus permission bits.
    public var permissions: UInt32?
    public var accessTime: UInt32?
    public var modifyTime: UInt32?
    public var extended: [(String, String)] = []

    public init(size: UInt64? = nil, uid: UInt32? = nil, gid: UInt32? = nil, permissions: UInt32? = nil,
                accessTime: UInt32? = nil, modifyTime: UInt32? = nil, extended: [(String, String)] = []) {
        self.size = size
        self.uid = uid
        self.gid = gid
        self.permissions = permissions
        self.accessTime = accessTime
        self.modifyTime = modifyTime
        self.extended = extended
    }

    public static func == (a: SFTPAttributes, b: SFTPAttributes) -> Bool {
        a.size == b.size && a.uid == b.uid && a.gid == b.gid && a.permissions == b.permissions
            && a.accessTime == b.accessTime && a.modifyTime == b.modifyTime
            && a.extended.map(\.0) == b.extended.map(\.0) && a.extended.map(\.1) == b.extended.map(\.1)
    }

    static let flagSize: UInt32 = 0x1
    static let flagUIDGID: UInt32 = 0x2
    static let flagPermissions: UInt32 = 0x4
    static let flagACModTime: UInt32 = 0x8
    static let flagExtended: UInt32 = 0x8000_0000

    /// What kind of file the mode bits say (nil without permissions).
    public var kind: RemoteFileKind? {
        guard let permissions else { return nil }
        return RemoteFileKind(mode: permissions)
    }

    public var modified: Date? { modifyTime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

/// The file type, from st_mode's S_IFMT bits.
public enum RemoteFileKind: String, Sendable, Equatable {
    case file, directory, symlink, other

    init(mode: UInt32) {
        switch mode & 0o170000 {
        case 0o100000: self = .file
        case 0o040000: self = .directory
        case 0o120000: self = .symlink
        default: self = .other
        }
    }
}

// MARK: - Byte writer / reader

struct SFTPWriter {
    var bytes: [UInt8] = []

    mutating func u8(_ value: UInt8) { bytes.append(value) }

    mutating func u32(_ value: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(truncatingIfNeeded: value >> 32))
        u32(UInt32(truncatingIfNeeded: value))
    }

    mutating func string(_ value: Data) {
        u32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func string(_ value: String) { string(Data(value.utf8)) }

    mutating func attributes(_ attrs: SFTPAttributes) {
        var flags: UInt32 = 0
        if attrs.size != nil { flags |= SFTPAttributes.flagSize }
        if attrs.uid != nil && attrs.gid != nil { flags |= SFTPAttributes.flagUIDGID }
        if attrs.permissions != nil { flags |= SFTPAttributes.flagPermissions }
        if attrs.accessTime != nil && attrs.modifyTime != nil { flags |= SFTPAttributes.flagACModTime }
        if !attrs.extended.isEmpty { flags |= SFTPAttributes.flagExtended }
        u32(flags)
        if let size = attrs.size { u64(size) }
        if let uid = attrs.uid, let gid = attrs.gid { u32(uid); u32(gid) }
        if let permissions = attrs.permissions { u32(permissions) }
        if let atime = attrs.accessTime, let mtime = attrs.modifyTime { u32(atime); u32(mtime) }
        if !attrs.extended.isEmpty {
            u32(UInt32(attrs.extended.count))
            for (type, data) in attrs.extended { string(type); string(data) }
        }
    }

    /// Wraps a payload as a packet: uint32 length (type + payload), type, payload.
    static func packet(_ type: SFTPPacketType, _ body: (inout SFTPWriter) -> Void) -> Data {
        var payload = SFTPWriter()
        body(&payload)
        var out = SFTPWriter()
        out.bytes.reserveCapacity(payload.bytes.count + 5)
        out.u32(UInt32(payload.bytes.count + 1))
        out.u8(type.rawValue)
        out.bytes.append(contentsOf: payload.bytes)
        return Data(out.bytes)
    }
}

struct SFTPReader {
    let data: Data
    private(set) var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }
    var isAtEnd: Bool { remaining == 0 }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw SFTPError.protocolViolation("packet ended early") }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.protocolViolation("packet ended early") }
        var value: UInt32 = 0
        for i in 0..<4 { value = value << 8 | UInt32(data[offset + i]) }
        offset += 4
        return value
    }

    mutating func u64() throws -> UInt64 {
        let high = try u32(), low = try u32()
        return UInt64(high) << 32 | UInt64(low)
    }

    mutating func bytes() throws -> Data {
        let count = Int(try u32())
        guard remaining >= count else { throw SFTPError.protocolViolation("string longer than its packet") }
        defer { offset += count }
        return data[offset..<(offset + count)]
    }

    mutating func string() throws -> String {
        let raw = try bytes()
        // File names are bytes on the server; show invalid UTF-8 with replacement marks.
        return String(decoding: raw, as: UTF8.self)
    }

    mutating func attributes() throws -> SFTPAttributes {
        let flags = try u32()
        var attrs = SFTPAttributes()
        if flags & SFTPAttributes.flagSize != 0 { attrs.size = try u64() }
        if flags & SFTPAttributes.flagUIDGID != 0 { attrs.uid = try u32(); attrs.gid = try u32() }
        if flags & SFTPAttributes.flagPermissions != 0 { attrs.permissions = try u32() }
        if flags & SFTPAttributes.flagACModTime != 0 { attrs.accessTime = try u32(); attrs.modifyTime = try u32() }
        if flags & SFTPAttributes.flagExtended != 0 {
            let count = try u32()
            guard count <= 4096 else { throw SFTPError.protocolViolation("too many extended attributes") }
            for _ in 0..<count { attrs.extended.append((try string(), try string())) }
        }
        return attrs
    }
}

// MARK: - Requests

/// One request the client sends. `id` is filled in at send time (INIT has none).
enum SFTPRequest: Equatable {
    case initialize(version: UInt32)
    case open(path: String, flags: SFTPOpenFlags, attributes: SFTPAttributes)
    case close(handle: Data)
    case read(handle: Data, offset: UInt64, length: UInt32)
    case write(handle: Data, offset: UInt64, data: Data)
    case lstat(path: String)
    case fstat(handle: Data)
    case setstat(path: String, attributes: SFTPAttributes)
    case opendir(path: String)
    case readdir(handle: Data)
    case remove(path: String)
    case mkdir(path: String, attributes: SFTPAttributes)
    case rmdir(path: String)
    case realpath(path: String)
    case stat(path: String)
    case rename(from: String, to: String)
    case readlink(path: String)
    case extended(name: String, payload: Data)

    static func == (a: SFTPRequest, b: SFTPRequest) -> Bool { a.encode(id: 0) == b.encode(id: 0) }

    func encode(id: UInt32) -> Data {
        switch self {
        case .initialize(let version):
            return SFTPWriter.packet(.initialize) { $0.u32(version) }
        case .open(let path, let flags, let attributes):
            return SFTPWriter.packet(.open) { $0.u32(id); $0.string(path); $0.u32(flags.rawValue); $0.attributes(attributes) }
        case .close(let handle):
            return SFTPWriter.packet(.close) { $0.u32(id); $0.string(handle) }
        case .read(let handle, let offset, let length):
            return SFTPWriter.packet(.read) { $0.u32(id); $0.string(handle); $0.u64(offset); $0.u32(length) }
        case .write(let handle, let offset, let data):
            return SFTPWriter.packet(.write) { $0.u32(id); $0.string(handle); $0.u64(offset); $0.string(data) }
        case .lstat(let path):
            return SFTPWriter.packet(.lstat) { $0.u32(id); $0.string(path) }
        case .fstat(let handle):
            return SFTPWriter.packet(.fstat) { $0.u32(id); $0.string(handle) }
        case .setstat(let path, let attributes):
            return SFTPWriter.packet(.setstat) { $0.u32(id); $0.string(path); $0.attributes(attributes) }
        case .opendir(let path):
            return SFTPWriter.packet(.opendir) { $0.u32(id); $0.string(path) }
        case .readdir(let handle):
            return SFTPWriter.packet(.readdir) { $0.u32(id); $0.string(handle) }
        case .remove(let path):
            return SFTPWriter.packet(.remove) { $0.u32(id); $0.string(path) }
        case .mkdir(let path, let attributes):
            return SFTPWriter.packet(.mkdir) { $0.u32(id); $0.string(path); $0.attributes(attributes) }
        case .rmdir(let path):
            return SFTPWriter.packet(.rmdir) { $0.u32(id); $0.string(path) }
        case .realpath(let path):
            return SFTPWriter.packet(.realpath) { $0.u32(id); $0.string(path) }
        case .stat(let path):
            return SFTPWriter.packet(.stat) { $0.u32(id); $0.string(path) }
        case .rename(let from, let to):
            return SFTPWriter.packet(.rename) { $0.u32(id); $0.string(from); $0.string(to) }
        case .readlink(let path):
            return SFTPWriter.packet(.readlink) { $0.u32(id); $0.string(path) }
        case .extended(let name, let payload):
            return SFTPWriter.packet(.extended) { w in
                w.u32(id)
                w.string(name)
                w.bytes.append(contentsOf: payload)
            }
        }
    }

    /// posix-rename@openssh.com: oldpath, newpath; replaces an existing target atomically.
    static func posixRename(from: String, to: String) -> SFTPRequest {
        var w = SFTPWriter()
        w.string(from)
        w.string(to)
        return .extended(name: "posix-rename@openssh.com", payload: Data(w.bytes))
    }
}

// MARK: - Responses

/// One entry of a NAME response.
public struct SFTPName: Sendable, Equatable {
    public var filename: String
    /// `ls -l` style line; informational only (the draft says not to parse it).
    public var longname: String
    public var attributes: SFTPAttributes

    public init(filename: String, longname: String, attributes: SFTPAttributes) {
        self.filename = filename
        self.longname = longname
        self.attributes = attributes
    }
}

enum SFTPResponse: Equatable {
    case version(UInt32, extensions: [String: Data])
    case status(id: UInt32, code: UInt32, message: String)
    case handle(id: UInt32, Data)
    case data(id: UInt32, Data)
    case name(id: UInt32, [SFTPName])
    case attrs(id: UInt32, SFTPAttributes)
    case extendedReply(id: UInt32, Data)

    var id: UInt32? {
        switch self {
        case .version: return nil
        case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _),
             .attrs(let id, _), .extendedReply(let id, _):
            return id
        }
    }

    /// Decodes one packet body: type byte, then payload (the length prefix already removed).
    static func decode(_ body: Data) throws -> SFTPResponse {
        var r = SFTPReader(body)
        let rawType = try r.u8()
        guard let type = SFTPPacketType(rawValue: rawType) else {
            throw SFTPError.protocolViolation("unknown packet type \(rawType)")
        }
        switch type {
        case .version:
            let version = try r.u32()
            var extensions: [String: Data] = [:]
            while !r.isAtEnd {
                let name = try r.string()
                extensions[name] = try r.bytes()
            }
            return .version(version, extensions: extensions)
        case .status:
            let id = try r.u32()
            let code = try r.u32()
            // Version 3 adds message and language; very old servers omit them.
            let message = r.isAtEnd ? "" : try r.string()
            if !r.isAtEnd { _ = try r.string() }
            return .status(id: id, code: code, message: message)
        case .handle:
            return .handle(id: try r.u32(), try r.bytes())
        case .data:
            return .data(id: try r.u32(), try r.bytes())
        case .name:
            let id = try r.u32()
            let count = try r.u32()
            var names: [SFTPName] = []
            names.reserveCapacity(Int(min(count, 4096)))
            for _ in 0..<count {
                names.append(SFTPName(filename: try r.string(), longname: try r.string(), attributes: try r.attributes()))
            }
            return .name(id: id, names)
        case .attrs:
            return .attrs(id: try r.u32(), try r.attributes())
        case .extendedReply:
            let id = try r.u32()
            return .extendedReply(id: id, Data(body[r.offset...]))
        default:
            throw SFTPError.protocolViolation("unexpected packet type \(rawType) from the server")
        }
    }

    // Encoders for test servers (the client never sends these).
    func encode() -> Data {
        switch self {
        case .version(let version, let extensions):
            return SFTPWriter.packet(.version) { w in
                w.u32(version)
                for (name, data) in extensions.sorted(by: { $0.key < $1.key }) { w.string(name); w.string(data) }
            }
        case .status(let id, let code, let message):
            return SFTPWriter.packet(.status) { $0.u32(id); $0.u32(code); $0.string(message); $0.string("en") }
        case .handle(let id, let handle):
            return SFTPWriter.packet(.handle) { $0.u32(id); $0.string(handle) }
        case .data(let id, let data):
            return SFTPWriter.packet(.data) { $0.u32(id); $0.string(data) }
        case .name(let id, let names):
            return SFTPWriter.packet(.name) { w in
                w.u32(id)
                w.u32(UInt32(names.count))
                for name in names { w.string(name.filename); w.string(name.longname); w.attributes(name.attributes) }
            }
        case .attrs(let id, let attrs):
            return SFTPWriter.packet(.attrs) { $0.u32(id); $0.attributes(attrs) }
        case .extendedReply(let id, let data):
            return SFTPWriter.packet(.extendedReply) { w in w.u32(id); w.bytes.append(contentsOf: data) }
        }
    }
}

/// Splits a byte stream into packet bodies (type + payload).
struct SFTPFramer {
    /// Larger than any packet a sane server sends (OpenSSH caps at 256 KiB).
    static let maximumPacket = 4 * 1024 * 1024

    private var buffer: [UInt8] = []
    /// Bytes before this index are consumed; compacted once they dominate.
    private var head = 0

    mutating func append(_ data: Data) { buffer.append(contentsOf: data) }

    /// Bytes buffered and not yet returned as a packet.
    var pending: Int { buffer.count - head }

    /// The next complete packet body, or nil until more bytes arrive.
    mutating func next() throws -> Data? {
        guard buffer.count - head >= 4 else { compact(); return nil }
        var length = 0
        for i in 0..<4 { length = length << 8 | Int(buffer[head + i]) }
        guard length >= 1, length <= Self.maximumPacket else {
            throw SFTPError.protocolViolation("bad packet length \(length)")
        }
        guard buffer.count - head >= 4 + length else { compact(); return nil }
        let body = Data(buffer[(head + 4)..<(head + 4 + length)])
        head += 4 + length
        return body
    }

    private mutating func compact() {
        guard head > 0 else { return }
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else if head >= 64 * 1024 || head * 2 >= buffer.count {
            buffer.removeSubrange(0..<head)
        } else {
            return
        }
        head = 0
    }
}
