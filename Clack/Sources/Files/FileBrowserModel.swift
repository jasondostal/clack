import ClackSFTP
import ClackTransport
import Foundation

/// One upload or download the browser started.
struct FileTransfer: Identifiable, Equatable {
    enum Direction: Equatable { case download, upload }
    enum State: Equatable {
        case running
        case done
        case failed(String)
        case cancelled
    }

    let id: UUID
    let name: String
    let direction: Direction
    /// The remote path (download source, upload destination).
    let remotePath: String
    var completed: UInt64 = 0
    var total: UInt64?
    var state: State = .running

    var isRunning: Bool { state == .running }
    var fraction: Double? { TransferProgress(completed: completed, total: total).fraction }
}

/// What to do with a file once it is downloaded.
enum DownloadPurpose: Equatable {
    /// Quick Look.
    case preview
    /// The system exporter ("Save to Files").
    case save
    /// The share sheet.
    case share
}

/// A downloaded file handed to the system UI.
struct FileHandoff: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let purpose: DownloadPurpose
}

/// A message over the listing: what just failed (or worked), in words.
struct BrowserNotice: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var isError = true
}

/// The file browser's state and actions, independent of the views and of the wire:
/// it talks to a `RemoteFileSystem` (SFTP in the app, `DemoFileSystem` in the demo
/// and tests).
///
/// - Starts at the login directory (realpath "."), lists folders first, then by
///   name, dotfiles hidden unless `showHidden`.
/// - A failed listing keeps the folder you were in and says why.
/// - A dropped connection moves to `.lost`; `reconnect()` comes back to the same folder.
/// - Transfers run concurrently, report progress, and can be cancelled. Downloads go
///   to a private temporary folder that is removed on `close()`.
@MainActor
final class FileBrowserModel: ObservableObject {
    typealias DirectoryLookup = @Sendable () async -> String?
    typealias Connect = @MainActor () async throws -> any RemoteFileSystem

    enum Phase: Equatable {
        case connecting
        case ready
        /// Couldn't connect at all (credentials, host key, network).
        case failed(String)
        /// Was connected; the connection went away.
        case lost(String)
    }

    @Published private(set) var phase: Phase = .connecting
    /// The folder shown. nil until the first listing.
    @Published private(set) var path: String?
    @Published private(set) var entries: [RemoteFileEntry] = []
    /// Symlinks whose target is a directory (they sort and open as folders).
    @Published private(set) var linkedDirectories: Set<String> = []
    @Published private(set) var isLoading = false
    @Published var showHidden = false
    @Published var query = ""
    @Published var notice: BrowserNotice?
    @Published private(set) var transfers: [FileTransfer] = []
    @Published var handoff: FileHandoff?

    private let connect: Connect
    private let downloadsDirectory: URL
    private var fileSystem: (any RemoteFileSystem)?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var loadGeneration = 0
    private var closed = false
    /// Tried once, before the login directory (the terminal's working directory, when
    /// Files is opened from a session).
    private var startPath: String?

    init(connect: @escaping Connect, downloadsDirectory: URL? = nil, startPath: String? = nil) {
        self.connect = connect
        self.startPath = startPath
        self.downloadsDirectory = downloadsDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("Clack Downloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    // MARK: Derived

    /// What the list shows: hidden files filtered, folders first, then by name the way
    /// Finder sorts ("file2" before "file10", case-insensitive).
    var visibleEntries: [RemoteFileEntry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = text.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(text) }
        return Self.arrange(matches, showHidden: showHidden, linkedDirectories: linkedDirectories)
    }

    nonisolated static func arrange(_ entries: [RemoteFileEntry], showHidden: Bool,
                                    linkedDirectories: Set<String> = []) -> [RemoteFileEntry] {
        entries
            .filter { showHidden || !$0.isHidden }
            .sorted { a, b in
                let aFolder = a.kind == .directory || linkedDirectories.contains(a.path)
                let bFolder = b.kind == .directory || linkedDirectories.contains(b.path)
                if aFolder != bFolder { return aFolder }
                let order = a.name.localizedStandardCompare(b.name)
                return order == .orderedSame ? a.name < b.name : order == .orderedAscending
            }
    }

    /// How many dotfiles the toggle would show.
    var hiddenCount: Int { entries.filter(\.isHidden).count }

    func isFolder(_ entry: RemoteFileEntry) -> Bool {
        entry.kind == .directory || linkedDirectories.contains(entry.path)
    }

    var breadcrumbs: [(name: String, path: String)] {
        path.map(RemotePath.breadcrumbs) ?? []
    }

    var canGoUp: Bool { path.map { $0 != "/" } ?? false }
    var activeTransfers: [FileTransfer] { transfers.filter(\.isRunning) }
    var isConnected: Bool { phase == .ready && fileSystem != nil }

    // MARK: Connection

    /// Connects and lists the login directory (or `path`, after a reconnect).
    func start(locate: DirectoryLookup? = nil) async {
        guard !closed else { return }
        phase = .connecting
        do {
            // While SFTP connects, a live terminal may be able to tell us
            // its current directory. Reconnects keep the folder being browsed.
            async let current = locate?()
            let fs = try await connect()
            let initialPath = await current ?? startPath
            guard !closed else {
                await fs.close()
                return
            }
            fileSystem = fs
            phase = .ready
            var fallback: String?
            if path == nil, let preferred = initialPath {
                startPath = nil
                await load(preferred, isNavigation: true)
                if path != nil { return }
                // A dropped connection says so itself; a folder that can't be listed
                // here (gone, no permission, another machine's) falls back to home.
                guard phase == .ready, !closed else { return }
                fallback = "Couldn't open the terminal's folder \u{201C}\(preferred)\u{201D}. This is your home folder."
            }
            let target: String
            if let path { target = path } else { target = try await fs.realPath(".") }
            await load(target, isNavigation: path == nil)
            if path == nil { path = target }
            if let fallback, notice == nil, phase == .ready { notice = BrowserNotice(text: fallback) }
        } catch is CancellationError {
            phase = .failed("Cancelled.")
        } catch {
            if fileSystem == nil {
                phase = .failed(Self.describe(error))
            } else {
                handle(error)
            }
        }
    }

    /// After `.lost` or `.failed`: a new connection, back to the same folder.
    func reconnect() async {
        if let old = fileSystem {
            fileSystem = nil
            await old.close()
        }
        await start()
    }

    /// Cancels transfers, closes the connection, removes downloaded files. Idempotent.
    func close() async {
        guard !closed else { return }
        closed = true
        // Cancel transfers and give them a moment to clean up (a cancelled upload
        // removes its partial file) before the connection goes.
        let running = Array(tasks.values)
        tasks.removeAll()
        running.forEach { $0.cancel() }
        if !running.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for task in running { await task.value } }
                group.addTask { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                await group.next()
                group.cancelAll()
            }
        }
        if let fs = fileSystem {
            fileSystem = nil
            await fs.close()
        }
        try? FileManager.default.removeItem(at: downloadsDirectory)
    }

    // MARK: Navigation

    func open(_ entry: RemoteFileEntry) async {
        if isFolder(entry) {
            await navigate(to: entry.path)
        } else {
            download(entry, for: .preview)
        }
    }

    func navigate(to path: String) async {
        await load(path, isNavigation: true)
    }

    func goUp() async {
        guard let path, canGoUp else { return }
        await navigate(to: RemotePath.parent(of: path))
    }

    func refresh() async {
        guard let path, !closed else { return }
        await load(path, isNavigation: false)
    }

    /// Lists `target`. A newer load wins over an older one still in flight. On failure
    /// the current folder stays and the notice says why.
    private func load(_ target: String, isNavigation: Bool) async {
        guard let fs = fileSystem, phase == .ready else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let listed = try await fs.list(target)
            let links = await Self.directoryLinks(in: listed, fs: fs)
            guard generation == loadGeneration, !closed else { return }
            entries = listed
            linkedDirectories = links
            if path != target { query = "" }
            path = target
            if isNavigation { notice = nil }
        } catch {
            guard generation == loadGeneration else { return }
            handle(error)
        }
    }

    /// Which symlinks point at directories (stat follows them). Errors (dangling
    /// links) just mean "not a folder".
    nonisolated private static func directoryLinks(in entries: [RemoteFileEntry], fs: any RemoteFileSystem) async -> Set<String> {
        let links = entries.filter { $0.kind == .symlink }.map(\.path)
        guard !links.isEmpty else { return [] }
        return await withTaskGroup(of: String?.self) { group in
            for link in links.prefix(200) {
                group.addTask { (try? await fs.stat(link))?.kind == .directory ? link : nil }
            }
            var found = Set<String>()
            for await path in group { if let path { found.insert(path) } }
            return found
        }
    }

    // MARK: Mutations

    /// Problems with a name typed for a new folder or a rename, or nil when it's fine.
    func nameProblem(_ name: String, excluding current: String? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Type a name." }
        if trimmed.contains("/") { return "A name can't contain \u{201C}/\u{201D}." }
        if trimmed == "." || trimmed == ".." { return "\u{201C}\(trimmed)\u{201D} is reserved." }
        if trimmed != current, entries.contains(where: { $0.name == trimmed }) {
            return "Something called \u{201C}\(trimmed)\u{201D} is already here."
        }
        return nil
    }

    @discardableResult
    func makeFolder(named name: String) async -> Bool {
        guard let fs = fileSystem, let path else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard nameProblem(trimmed) == nil else { return false }
        do {
            try await fs.makeDirectory(RemotePath.join(path, trimmed))
            await refresh()
            return true
        } catch {
            handle(error)
            return false
        }
    }

    @discardableResult
    func rename(_ entry: RemoteFileEntry, to name: String) async -> Bool {
        guard let fs = fileSystem, let path else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == entry.name { return true }
        guard nameProblem(trimmed, excluding: entry.name) == nil else { return false }
        do {
            try await fs.rename(entry.path, to: RemotePath.join(path, trimmed))
            await refresh()
            return true
        } catch {
            handle(error)
            return false
        }
    }

    /// Deletes a file or link, or a folder with everything in it.
    @discardableResult
    func delete(_ entry: RemoteFileEntry) async -> Bool {
        guard let fs = fileSystem else { return false }
        do {
            if entry.kind == .directory {
                try await fs.removeTree(entry.path)
            } else {
                try await fs.removeFile(entry.path)
            }
            await refresh()
            return true
        } catch {
            handle(error)
            await refresh()
            return false
        }
    }

    // MARK: Transfers

    /// Downloads into this session's private folder, then hands the file to the system
    /// UI for `purpose`. Returns the transfer's id.
    @discardableResult
    func download(_ entry: RemoteFileEntry, for purpose: DownloadPurpose?) -> UUID? {
        guard let fs = fileSystem else { return nil }
        let id = UUID()
        let folder = downloadsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(entry.name)
        transfers.append(FileTransfer(id: id, name: entry.name, direction: .download, remotePath: entry.path,
                                      total: entry.size))
        let throttle = ProgressThrottle()
        tasks[id] = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let count = try await fs.download(entry.path, to: destination) { progress in
                    guard throttle.shouldReport(progress) else { return }
                    Task { @MainActor in self?.update(id, progress) }
                }
                self?.finish(id, .done, completed: count)
                if let purpose, !(self?.closed ?? true) { self?.handoff = FileHandoff(url: destination, purpose: purpose) }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                self?.finish(id, error: error)
            }
        }
        return id
    }

    /// Names in `urls` that already exist in this folder (an upload would replace them).
    func conflicts(for urls: [URL]) -> [String] {
        let present = Set(entries.map(\.name))
        return urls.map(\.lastPathComponent).filter { present.contains($0) }
    }

    /// Uploads each file into the current folder (replacing same-named files). URLs from
    /// the document picker are security-scoped; access is held for the transfer.
    @discardableResult
    func upload(_ urls: [URL], replacing confirmed: Set<String> = []) -> [UUID] {
        guard let fs = fileSystem, let path else { return [] }
        let names = urls.map(\.lastPathComponent)
        let busy = Set(activeTransfers.filter { $0.direction == .upload }.map(\.remotePath))
        guard Set(names).count == names.count,
              !names.contains(where: { busy.contains(RemotePath.join(path, $0)) }) else {
            notice = BrowserNotice(text: "Two uploads have the same name. Upload one at a time or rename one first.")
            return []
        }
        var ids: [UUID] = []
        for url in urls {
            let id = UUID()
            ids.append(id)
            let remote = RemotePath.join(path, url.lastPathComponent)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value
            transfers.append(FileTransfer(id: id, name: url.lastPathComponent, direction: .upload, remotePath: remote, total: size))
            let throttle = ProgressThrottle()
            let folder = path
            tasks[id] = Task { [weak self] in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let count = try await fs.uploadFile(from: url, to: remote, replacing: confirmed.contains(url.lastPathComponent)) { progress in
                        guard throttle.shouldReport(progress) else { return }
                        Task { @MainActor in self?.update(id, progress) }
                    }
                    self?.finish(id, .done, completed: count)
                    if self?.path == folder { await self?.refresh() }
                } catch {
                    self?.finish(id, error: error)
                    if self?.path == folder { await self?.refresh() }
                }
            }
        }
        return ids
    }

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
    }

    func cancelAllTransfers() {
        for transfer in activeTransfers { cancel(transfer.id) }
    }

    /// Removes finished, failed and cancelled transfers from the list.
    func clearFinishedTransfers() {
        transfers.removeAll { !$0.isRunning }
    }

    private func update(_ id: UUID, _ progress: TransferProgress) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].isRunning else { return }
        transfers[index].completed = max(transfers[index].completed, progress.completed)
        if let total = progress.total { transfers[index].total = total }
    }

    private func finish(_ id: UUID, _ state: FileTransfer.State, completed: UInt64? = nil) {
        tasks[id] = nil
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].state = state
        if let completed {
            transfers[index].completed = completed
            if transfers[index].total == nil || state == .done { transfers[index].total = completed }
        }
    }

    private func finish(_ id: UUID, error: Error) {
        if error is CancellationError {
            finish(id, .cancelled)
            return
        }
        finish(id, .failed(Self.describe(error)))
        if Self.isConnectionError(error) { handle(error) }
    }

    // MARK: Errors

    private func handle(_ error: Error) {
        if error is CancellationError { return }
        if Self.isConnectionError(error) {
            if !closed { phase = .lost(Self.describe(error)) }
            return
        }
        notice = BrowserNotice(text: Self.describe(error))
    }

    nonisolated static func isConnectionError(_ error: Error) -> Bool {
        switch error as? SFTPError {
        case .connectionLost?, .closed?: return true
        default: return false
        }
    }

    /// A sentence for the user.
    nonisolated static func describe(_ error: Error) -> String {
        if let error = error as? SFTPError {
            switch error {
            case .noSuchFile(let path, _):
                return path.map { "\u{201C}\(RemotePath.name(of: $0))\u{201D} isn't there any more." } ?? "No such file."
            case .permissionDenied(let path, _):
                return path.map { "You don't have permission for \u{201C}\(RemotePath.name(of: $0))\u{201D}." }
                    ?? "Permission denied."
            case .failure(let path, let message):
                let name = path.map { "\u{201C}\(RemotePath.name(of: $0))\u{201D}: " } ?? ""
                return name + message + (message.hasSuffix(".") ? "" : ".")
            case .connectionLost(let message):
                return message
            default:
                return error.description
            }
        }
        if let error = error as? TransportError {
            // Same words as the terminal's ended card.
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
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return String(describing: error)
    }
}

/// Lets through the first and last progress reports and at most ~10 a second between.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private let interval: TimeInterval

    init(interval: TimeInterval = 0.1) { self.interval = interval }

    func shouldReport(_ progress: TransferProgress) -> Bool {
        lock.withLock {
            let now = Date()
            let finished = progress.total.map { progress.completed >= $0 } ?? false
            guard progress.completed == 0 || finished || now.timeIntervalSince(last) >= interval else { return false }
            last = now
            return true
        }
    }
}
