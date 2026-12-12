import ClackSFTP
import Foundation

/// An in-memory `RemoteFileSystem`: the file browser's demo mode and screenshots
/// (no server), and the fake the browser's tests drive.
///
/// Behaves like an OpenSSH sftp-server would for the calls the browser makes:
/// listings carry kind, size, mtime and permissions; errors are the same `SFTPError`
/// cases with the path; transfers stream in chunks, report progress, and stop when
/// the task is cancelled. Knobs slow transfers down, fail chosen calls, or drop the
/// "connection".
final class DemoFileSystem: RemoteFileSystem, @unchecked Sendable {
    struct Node: Equatable {
        var kind: RemoteFileKind
        /// File bytes, when they are real (text files, uploads).
        var content: Data?
        /// Size of a file without `content` (its bytes are made up on download).
        var size: UInt64 = 0
        var permissions: UInt32
        var modified: Date
        var target: String?

        var byteCount: UInt64 { content.map { UInt64($0.count) } ?? size }
    }

    enum Operation: Hashable { case realPath, list, stat, download, upload, makeDirectory, removeDirectory, removeFile, rename, setPermissions }

    private let lock = NSLock()
    private var nodes: [String: Node]
    private let home: String
    private var failures: [Operation: SFTPError] = [:]
    private var dropped: SFTPError?
    private var closed = false
    private var _calls: [Operation] = []

    /// Bytes per transfer step, and the pause after each (progress you can watch).
    var chunkSize = 256 * 1024
    var chunkDelay: TimeInterval = 0

    init(home: String = "/home/demo", nodes: [String: Node]) {
        self.home = home
        self.nodes = nodes
        if self.nodes["/"] == nil { self.nodes["/"] = Node(kind: .directory, permissions: 0o755, modified: Date()) }
    }

    // MARK: Knobs and inspection

    /// The next call of `operation` fails with `error` (once).
    func failNext(_ operation: Operation, with error: SFTPError) { lock.withLock { failures[operation] = error } }
    /// From now on every call fails with connectionLost, as after a dropped network.
    func dropConnection(_ message: String = "The network connection was lost.") {
        lock.withLock { dropped = .connectionLost(message) }
    }
    var isClosed: Bool { lock.withLock { closed } }
    var calls: [Operation] { lock.withLock { _calls } }
    func node(_ path: String) -> Node? { lock.withLock { nodes[path] } }
    func setNode(_ path: String, _ node: Node?) { lock.withLock { nodes[path] = node } }
    var paths: [String] { lock.withLock { nodes.keys.sorted() } }

    private func begin(_ operation: Operation) throws {
        try lock.withLock {
            _calls.append(operation)
            if closed { throw SFTPError.closed }
            if let dropped { throw dropped }
            if let failure = failures.removeValue(forKey: operation) { throw failure }
        }
    }

    private static func parent(_ path: String) -> String { RemotePath.parent(of: path) }

    private func entry(_ path: String, _ node: Node) -> RemoteFileEntry {
        RemoteFileEntry(name: RemotePath.name(of: path), path: path, kind: node.kind,
                        size: node.kind == .directory ? 4096 : node.byteCount,
                        modified: node.modified, permissions: node.permissions)
    }

    private func attributes(_ node: Node) -> SFTPAttributes {
        let type: UInt32
        switch node.kind {
        case .file: type = 0o100000
        case .directory: type = 0o040000
        case .symlink: type = 0o120000
        case .other: type = 0o010000
        }
        return SFTPAttributes(size: node.byteCount, permissions: type | node.permissions,
                              accessTime: UInt32(node.modified.timeIntervalSince1970),
                              modifyTime: UInt32(node.modified.timeIntervalSince1970))
    }

    /// Follows symlinks (a few levels).
    private func resolved(_ path: String) -> (String, Node)? {
        var current = path
        for _ in 0..<8 {
            guard let node = nodes[current] else { return nil }
            guard node.kind == .symlink, let target = node.target else { return (current, node) }
            current = target.hasPrefix("/") ? target : RemotePath.join(Self.parent(current), target)
        }
        return nil
    }

    // MARK: RemoteFileSystem

    func realPath(_ path: String) async throws -> String {
        try begin(.realPath)
        if path == "." || path.isEmpty { return home }
        return lock.withLock { resolved(path)?.0 ?? path }
    }

    func list(_ path: String) async throws -> [RemoteFileEntry] {
        try begin(.list)
        return try lock.withLock {
            guard let (directory, node) = resolved(path) else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            guard node.kind == .directory else { throw SFTPError.failure(path: path, message: "Not a directory") }
            guard node.permissions & 0o500 == 0o500 else { throw SFTPError.permissionDenied(path: path, message: "Permission denied") }
            return nodes.filter { $0.key != directory && Self.parent($0.key) == directory }
                .map { entry(RemotePath.join(path, RemotePath.name(of: $0.key)), $0.value) }
        }
    }

    func stat(_ path: String) async throws -> SFTPAttributes {
        try begin(.stat)
        return try lock.withLock {
            guard let (_, node) = resolved(path) else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            return attributes(node)
        }
    }

    func lstat(_ path: String) async throws -> SFTPAttributes {
        try begin(.stat)
        return try lock.withLock {
            guard let node = nodes[path] else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            return attributes(node)
        }
    }

    func download(_ remotePath: String, to localURL: URL, progress: TransferProgressHandler?) async throws -> UInt64 {
        try begin(.download)
        let node: Node = try lock.withLock {
            guard let (_, node) = resolved(remotePath) else { throw SFTPError.noSuchFile(path: remotePath, message: "No such file") }
            guard node.kind == .file else { throw SFTPError.failure(path: remotePath, message: "Not a regular file") }
            return node
        }
        let total = node.byteCount
        FileManager.default.createFile(atPath: localURL.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: localURL)
            defer { try? handle.close() }
            progress?(TransferProgress(completed: 0, total: total))
            var done: UInt64 = 0
            while done < total {
                try Task.checkCancellation()
                try checkConnection()
                let count = Int(min(UInt64(chunkSize), total - done))
                let piece: Data
                if let content = node.content {
                    piece = content.subdata(in: Int(done)..<(Int(done) + count))
                } else {
                    piece = Data(repeating: UInt8(truncatingIfNeeded: done / UInt64(max(chunkSize, 1))), count: count)
                }
                try handle.write(contentsOf: piece)
                done += UInt64(count)
                progress?(TransferProgress(completed: done, total: total))
                if chunkDelay > 0 { try await Task.sleep(nanoseconds: UInt64(chunkDelay * 1_000_000_000)) }
            }
            return done
        } catch {
            try? FileManager.default.removeItem(at: localURL)
            throw error
        }
    }

    func upload(from localURL: URL, to remotePath: String, progress: TransferProgressHandler?) async throws -> UInt64 {
        try await writeFile(from: localURL, to: remotePath, exclusive: false, permissions: nil, progress: progress)
    }

    func uploadNew(from localURL: URL, to path: String, permissions: UInt32?,
                          progress: TransferProgressHandler?) async throws -> UInt64 {
        try await writeFile(from: localURL, to: path, exclusive: true, permissions: permissions, progress: progress)
    }

    private func writeFile(from localURL: URL, to remotePath: String, exclusive: Bool,
                           permissions: UInt32?, progress: TransferProgressHandler?) async throws -> UInt64 {
        try begin(.upload)
        try lock.withLock {
            guard let parent = nodes[Self.parent(remotePath)], parent.kind == .directory else {
                throw SFTPError.noSuchFile(path: remotePath, message: "No such file")
            }
            guard parent.permissions & 0o200 != 0 else { throw SFTPError.permissionDenied(path: remotePath, message: "Permission denied") }
            if exclusive && nodes[remotePath] != nil { throw SFTPError.failure(path: remotePath, message: "File exists") }
            nodes[remotePath] = Node(kind: .file, content: Data(), permissions: permissions ?? 0o644, modified: Date())
        }
        var finished = false
        defer {
            if exclusive && !finished { lock.withLock { nodes[remotePath] = nil } }
        }
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.localFile("Couldn't read \(localURL.lastPathComponent).")
        }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value
        progress?(TransferProgress(completed: 0, total: total))
        var done: UInt64 = 0
        while let piece = try input.read(upToCount: chunkSize), !piece.isEmpty {
            try Task.checkCancellation()
            try checkConnection()
            lock.withLock { nodes[remotePath]?.content?.append(piece) }
            done += UInt64(piece.count)
            progress?(TransferProgress(completed: done, total: total))
            if chunkDelay > 0 { try await Task.sleep(nanoseconds: UInt64(chunkDelay * 1_000_000_000)) }
        }
        finished = true
        return done
    }

    private func checkConnection() throws {
        try lock.withLock {
            if closed { throw SFTPError.closed }
            if let dropped { throw dropped }
        }
    }

    func makeDirectory(_ path: String) async throws {
        try begin(.makeDirectory)
        try lock.withLock {
            guard nodes[path] == nil else { throw SFTPError.failure(path: path, message: "File exists") }
            guard let parent = nodes[Self.parent(path)], parent.kind == .directory else {
                throw SFTPError.noSuchFile(path: path, message: "No such file")
            }
            guard parent.permissions & 0o200 != 0 else { throw SFTPError.permissionDenied(path: path, message: "Permission denied") }
            nodes[path] = Node(kind: .directory, permissions: 0o755, modified: Date())
        }
    }

    func removeDirectory(_ path: String) async throws {
        try begin(.removeDirectory)
        try lock.withLock {
            guard let node = nodes[path] else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            guard node.kind == .directory else { throw SFTPError.failure(path: path, message: "Not a directory") }
            guard !nodes.keys.contains(where: { $0 != path && Self.parent($0) == path }) else {
                throw SFTPError.failure(path: path, message: "Directory not empty")
            }
            nodes.removeValue(forKey: path)
        }
    }

    func removeFile(_ path: String) async throws {
        try begin(.removeFile)
        try lock.withLock {
            guard let node = nodes[path] else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            guard node.kind != .directory else { throw SFTPError.failure(path: path, message: "Is a directory") }
            guard nodes[Self.parent(path)].map({ $0.permissions & 0o200 != 0 }) ?? false else {
                throw SFTPError.permissionDenied(path: path, message: "Permission denied")
            }
            nodes.removeValue(forKey: path)
        }
    }

    func rename(_ oldPath: String, to newPath: String) async throws {
        try begin(.rename)
        try lock.withLock {
            guard nodes[oldPath] != nil else { throw SFTPError.noSuchFile(path: oldPath, message: "No such file") }
            guard nodes[Self.parent(newPath)]?.kind == .directory else { throw SFTPError.noSuchFile(path: newPath, message: "No such file") }
            for (path, node) in nodes where path == oldPath || path.hasPrefix(oldPath + "/") {
                nodes.removeValue(forKey: path)
                nodes[newPath + path.dropFirst(oldPath.count)] = node
            }
        }
    }

    func setPermissions(_ path: String, _ permissions: UInt32) async throws {
        try begin(.setPermissions)
        try lock.withLock {
            guard nodes[path] != nil else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            nodes[path]?.permissions = permissions & 0o7777
        }
    }

    func readLink(_ path: String) async throws -> String {
        try begin(.stat)
        return try lock.withLock {
            guard let node = nodes[path], let target = node.target else { throw SFTPError.noSuchFile(path: path, message: "No such file") }
            return target
        }
    }

    func close() async {
        lock.withLock { closed = true }
    }
}

// MARK: - The demo tree

extension DemoFileSystem {
    /// A home directory that looks lived in, for the demo and the screenshots. Made-up
    /// names only; no real hosts or people.
    static func sample(now: Date = Date()) -> DemoFileSystem {
        func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }
        func dir(_ age: TimeInterval, _ permissions: UInt32 = 0o755) -> Node {
            Node(kind: .directory, permissions: permissions, modified: ago(age))
        }
        func text(_ body: String, _ age: TimeInterval, _ permissions: UInt32 = 0o644) -> Node {
            Node(kind: .file, content: Data(body.utf8), permissions: permissions, modified: ago(age))
        }
        func blob(_ size: UInt64, _ age: TimeInterval) -> Node {
            Node(kind: .file, size: size, permissions: 0o644, modified: ago(age))
        }
        let home = "/home/demo"
        let day: TimeInterval = 86_400
        let nodes: [String: Node] = [
            "/home": dir(200 * day),
            home: dir(2 * 3600),
            "\(home)/.bashrc": text("# ~/.bashrc\nexport EDITOR=vim\nalias ll='ls -la'\n", 90 * day),
            "\(home)/.ssh": dir(120 * day, 0o700),
            "\(home)/.ssh/authorized_keys": text("ssh-ed25519 AAAA… demo@laptop\n", 120 * day, 0o600),
            "\(home)/.config": dir(30 * day),
            "\(home)/projects": dir(3 * 3600),
            "\(home)/projects/clack-notes.md": text("# Notes\n\n- try mosh over the hotel wifi\n- tmux new -A -s main\n", 3 * 3600),
            "\(home)/projects/website": dir(4 * day),
            "\(home)/projects/website/index.html": text("<!doctype html>\n<title>Hello</title>\n<h1>Hello from the demo server</h1>\n", 4 * day),
            "\(home)/projects/website/style.css": text("body { font-family: system-ui; margin: 3rem; }\n", 4 * day),
            "\(home)/projects/scripts": dir(12 * day),
            "\(home)/projects/scripts/deploy.sh": text("#!/bin/sh\nset -e\nrsync -a site/ /srv/www/\n", 12 * day, 0o755),
            "\(home)/backups": dir(day),
            "\(home)/backups/home-2026-11-01.tar.gz": blob(48_300_000, 10 * day),
            "\(home)/backups/db-dump.sql.gz": blob(6_250_000, day),
            "\(home)/photos": dir(40 * day),
            "\(home)/photos/sunrise over the lake.jpg": blob(3_480_000, 40 * day),
            "\(home)/photos/ducks 🦆.heic": blob(2_150_000, 41 * day),
            "\(home)/Downloads": dir(6 * day),
            "\(home)/Downloads/firmware-v2.1.bin": blob(12_582_912, 6 * day),
            "\(home)/README.txt": text("This is Clack's demo file tree.\nNothing here is on a real server.\n", 25 * 60),
            "\(home)/todo.txt": text("1. back up the router config\n2. renew the cert\n", 50 * 60),
            "\(home)/notes.log": text(String(repeating: "12:00:01 service started\n", count: 400), 2 * day),
            "\(home)/www": Node(kind: .symlink, permissions: 0o777, modified: ago(60 * day), target: "\(home)/projects/website"),
            "\(home)/locked": dir(14 * day, 0o000),
        ]
        let demo = DemoFileSystem(home: home, nodes: nodes)
        demo.chunkSize = 512 * 1024
        demo.chunkDelay = 0.05
        return demo
    }

    /// What is directly in `directory` (links not followed), for the demo session's `ls`.
    func children(of directory: String) -> [(name: String, node: Node)] {
        lock.withLock {
            nodes.filter { $0.key != directory && Self.parent($0.key) == directory }
                .map { (name: RemotePath.name(of: $0.key), node: $0.value) }
        }
    }
}

/// The demo session's `ls`: the demo file tree's home folder (the one Demo files
/// browses), formatted and coloured the way GNU ls does on a typical server.
enum DemoListing {
    typealias Entry = (name: String, node: DemoFileSystem.Node)
    static let user = "demo"

    static func home(long: Bool, all: Bool, cols: Int, now: Date = Date()) -> String {
        let tree = DemoFileSystem.sample(now: now)
        var entries = tree.children(of: "/home/demo").filter { all || !$0.name.hasPrefix(".") }
        if all, let home = tree.node("/home/demo"), let parent = tree.node("/home") {
            entries += [(name: ".", node: home), (name: "..", node: parent)]
        }
        // ls's collation: case and leading dots ignored.
        entries.sort { (sortKey($0.name), $0.name) < (sortKey($1.name), $1.name) }
        return long ? longFormat(entries, now: now) : columns(entries, cols: cols)
    }

    static func sortKey(_ name: String) -> String {
        String(name.drop { $0 == "." }).lowercased()
    }

    static func coloured(_ name: String, _ node: DemoFileSystem.Node) -> String {
        switch node.kind {
        case .directory: return "\u{1b}[1;34m\(name)\u{1b}[0m"
        case .symlink: return "\u{1b}[1;36m\(name)\u{1b}[0m"
        case .file where node.permissions & 0o111 != 0: return "\u{1b}[1;32m\(name)\u{1b}[0m"
        default: return name
        }
    }

    /// Short format: names in columns, filled top to bottom, as many as the width allows.
    static func columns(_ entries: [Entry], cols: Int) -> String {
        guard !entries.isEmpty else { return "" }
        let width = (entries.map(\.name.count).max() ?? 0) + 2
        let perRow = max(1, cols / width)
        let rows = (entries.count + perRow - 1) / perRow
        var out = ""
        for row in 0..<rows {
            var line = ""
            for column in 0..<perRow {
                let index = column * rows + row
                guard index < entries.count else { break }
                let entry = entries[index]
                line += coloured(entry.name, entry.node)
                if (column + 1) * rows + row < entries.count {
                    line += String(repeating: " ", count: width - entry.name.count)
                }
            }
            out += line + "\r\n"
        }
        return out
    }

    /// Long format: mode, links, owner, group, size, date, name (-> target).
    static func longFormat(_ entries: [Entry], now: Date) -> String {
        let sizes: [UInt64] = entries.map {
            switch $0.node.kind {
            case .directory: return 4096
            case .symlink: return UInt64($0.node.target?.utf8.count ?? 0)
            default: return $0.node.byteCount
            }
        }
        let sizeWidth = sizes.map { String($0).count }.max() ?? 1
        let blocks = sizes.reduce(UInt64(0)) { $0 + ($1 + 4095) / 4096 * 4 }
        var out = "total \(blocks)\r\n"
        for (entry, size) in zip(entries, sizes) {
            let node = entry.node
            let type: String
            switch node.kind {
            case .directory: type = "d"
            case .symlink: type = "l"
            case .file: type = "-"
            case .other: type = "p"
            }
            var line = type + permissionString(node.permissions)
            line += " " + (node.kind == .directory ? "2" : "1")
            line += " \(user) \(user) "
            line += String(repeating: " ", count: sizeWidth - String(size).count) + String(size)
            line += " " + dateText(node.modified, now: now) + " " + coloured(entry.name, node)
            if node.kind == .symlink, let target = node.target { line += " -> " + target }
            out += line + "\r\n"
        }
        return out
    }

    /// "Nov  9 13:02" for the last six months, "Nov  9  2025" before.
    static func dateText(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = now.timeIntervalSince(date) < 180 * 86_400 ? "MMM d HH:mm" : "MMM d  yyyy"
        var text = formatter.string(from: date)
        // ls pads a one-digit day to two.
        if let space = text.firstIndex(of: " "), text[text.index(after: space)...].prefix(while: \.isNumber).count == 1 {
            text.insert(" ", at: space)
        }
        return text
    }

    static func permissionString(_ mode: UInt32) -> String {
        let letters: [(UInt32, Character)] = [(0o400, "r"), (0o200, "w"), (0o100, "x"), (0o040, "r"), (0o020, "w"),
                                              (0o010, "x"), (0o004, "r"), (0o002, "w"), (0o001, "x")]
        return String(letters.map { mode & $0.0 != 0 ? $0.1 : "-" })
    }
}
