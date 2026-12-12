import Foundation

/// One entry of a remote directory.
public struct RemoteFileEntry: Sendable, Equatable, Identifiable, Hashable {
    public var name: String
    /// Absolute path on the server (directory path + "/" + name).
    public var path: String
    /// What the entry itself is: a symlink is `.symlink`, whatever it points at.
    public var kind: RemoteFileKind
    public var size: UInt64?
    public var modified: Date?
    /// Permission bits only (0o7777), e.g. 0o644.
    public var permissions: UInt32?

    public var id: String { path }
    /// Dotfiles, which listings hide unless asked.
    public var isHidden: Bool { name.hasPrefix(".") }

    public init(name: String, path: String, kind: RemoteFileKind, size: UInt64? = nil,
                modified: Date? = nil, permissions: UInt32? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }

    /// "rwxr-xr-x"-style string for the permission bits (nil when unknown).
    public var permissionString: String? {
        guard let permissions else { return nil }
        let marks: [Character] = ["r", "w", "x"]
        return String((0..<9).map { bit in
            permissions & (1 << (8 - UInt32(bit))) != 0 ? marks[bit % 3] : "-"
        })
    }
}

/// How far a transfer has got.
public struct TransferProgress: Sendable, Equatable {
    /// Bytes acknowledged (upload) or written locally (download).
    public var completed: UInt64
    /// The file's size when the transfer started, if known.
    public var total: UInt64?

    public init(completed: UInt64, total: UInt64?) {
        self.completed = completed
        self.total = total
    }

    /// 0...1, or nil when the total is unknown.
    public var fraction: Double? {
        guard let total else { return nil }
        if total == 0 { return 1 }
        return min(1, Double(completed) / Double(total))
    }
}

public typealias TransferProgressHandler = @Sendable (TransferProgress) -> Void

/// What a file browser needs from a server, without the wire format. `SFTPClient` is
/// the real one; the app's demo mode and tests use in-memory ones.
///
/// Paths are absolute server paths ("/home/me/file"). Errors are `SFTPError` (or
/// `CancellationError` when the calling task is cancelled).
public protocol RemoteFileSystem: AnyObject, Sendable {
    /// The canonical absolute form of `path`; `"."` is the login directory.
    func realPath(_ path: String) async throws -> String
    /// The directory's entries without "." and "..", in server order.
    func list(_ path: String) async throws -> [RemoteFileEntry]
    /// Attributes, following a final symlink.
    func stat(_ path: String) async throws -> SFTPAttributes
    /// Attributes of the path itself (a symlink is reported as one).
    func lstat(_ path: String) async throws -> SFTPAttributes
    /// Streams the remote file into `localURL` (created or replaced). Cancelling the task
    /// stops the transfer, closes the remote handle and removes the partial local file.
    /// Returns the number of bytes written.
    @discardableResult
    func download(_ remotePath: String, to localURL: URL, progress: TransferProgressHandler?) async throws -> UInt64
    /// Streams `localURL` into the remote file (created or truncated). Cancelling stops it
    /// and closes the handle; the partial remote file is left for the caller to deal with.
    @discardableResult
    func upload(from localURL: URL, to remotePath: String, progress: TransferProgressHandler?) async throws -> UInt64
    /// Create exclusively and remove our own incomplete file on failure.
    func uploadNew(from localURL: URL, to path: String, permissions: UInt32?,
                   progress: TransferProgressHandler?) async throws -> UInt64
    func makeDirectory(_ path: String) async throws
    func removeDirectory(_ path: String) async throws
    func removeFile(_ path: String) async throws
    /// Renames, replacing an existing `newPath` when the server allows it.
    func rename(_ oldPath: String, to newPath: String) async throws
    /// Sets the permission bits (e.g. 0o644).
    func setPermissions(_ path: String, _ permissions: UInt32) async throws
    func readLink(_ path: String) async throws -> String
    /// Ends the session. Pending requests fail with `SFTPError.closed`.
    func close() async
}

extension RemoteFileSystem {
    /// Never open a selected replacement for truncation. Publish a completed
    /// sibling with one rename, or leave the original alone if rename is refused.
    public func uploadFile(from localURL: URL, to path: String, replacing: Bool,
                           progress: TransferProgressHandler? = nil) async throws -> UInt64 {
        guard replacing else {
            return try await uploadNew(from: localURL, to: path, permissions: nil, progress: progress)
        }
        let original = try await lstat(path)
        guard original.kind == .file, let mode = original.permissions else {
            throw SFTPError.failure(path: path, message: "Only regular files can be replaced")
        }
        let temporary = RemotePath.join(RemotePath.parent(of: path), ".clack-\(UUID().uuidString).part")
        let count = try await uploadNew(from: localURL, to: temporary, permissions: 0o600, progress: progress)
        do {
            try Task.checkCancellation()
            try await setPermissions(temporary, mode & 0o777)
            try Task.checkCancellation()
            try await rename(temporary, to: path)
            return count
        } catch {
            await Task { try? await self.removeFile(temporary) }.value
            if case SFTPError.failure = error {
                throw SFTPError.failure(path: path, message: "Couldn’t replace the file. Try a different name")
            }
            throw error
        }
    }

    /// Removes `path` and, for a directory, everything inside it, depth first. Symlinks
    /// are removed, never followed. Stops at the first error.
    public func removeTree(_ path: String) async throws {
        let attrs = try await lstat(path)
        guard attrs.kind == .directory else {
            try await removeFile(path)
            return
        }
        for entry in try await list(path) {
            try Task.checkCancellation()
            if entry.kind == .directory {
                try await removeTree(entry.path)
            } else {
                try await removeFile(entry.path)
            }
        }
        try await removeDirectory(path)
    }

    /// Whether something exists at `path` (lstat succeeds); other errors are thrown.
    public func exists(_ path: String) async throws -> Bool {
        do {
            _ = try await lstat(path)
            return true
        } catch SFTPError.noSuchFile {
            return false
        }
    }
}

/// Server path arithmetic (always "/"-separated, independent of the local OS).
public enum RemotePath {
    /// `name` inside `directory`.
    public static func join(_ directory: String, _ name: String) -> String {
        if directory.isEmpty { return name }
        if directory.hasSuffix("/") { return directory + name }
        return directory + "/" + name
    }

    /// The directory holding `path`; "/" for "/" and for top-level entries.
    public static func parent(of path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return "." }
        if slash == trimmed.startIndex { return "/" }
        return String(trimmed[..<slash])
    }

    /// The last component ("/" for the root).
    public static func name(of path: String) -> String {
        if path == "/" { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? trimmed
    }

    /// Each ancestor from the root down to `path` itself: ("/", "/"), ("home", "/home"), …
    public static func breadcrumbs(_ path: String) -> [(name: String, path: String)] {
        guard path.hasPrefix("/") else { return [(path, path)] }
        var crumbs: [(String, String)] = [("/", "/")]
        var current = ""
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            current += "/" + part
            crumbs.append((String(part), current))
        }
        return crumbs
    }

    /// Whether `name` can be a single path component.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}
