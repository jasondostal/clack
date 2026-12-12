import ClackSFTP
import ClackTransport
import XCTest
@testable import Clack

/// The file browser's model against the in-memory `DemoFileSystem`: navigation,
/// sorting, hidden files, transfers with progress and cancel, errors, a dropped
/// connection.
@MainActor
final class FileBrowserModelTests: XCTestCase {
    private typealias Node = DemoFileSystem.Node

    private func tree() -> DemoFileSystem {
        let now = Date()
        func dir(_ permissions: UInt32 = 0o755) -> Node { Node(kind: .directory, permissions: permissions, modified: now) }
        func file(_ text: String) -> Node { Node(kind: .file, content: Data(text.utf8), permissions: 0o644, modified: now) }
        let fs = DemoFileSystem(home: "/home/u", nodes: [
            "/home": dir(),
            "/home/u": dir(),
            "/home/u/file10.txt": file("ten"),
            "/home/u/file2.txt": file("two"),
            "/home/u/Zeta": dir(),
            "/home/u/alpha": dir(),
            "/home/u/.profile": file("hidden"),
            "/home/u/.cache": dir(),
            "/home/u/alpha/inner.txt": file("inner"),
            "/home/u/alpha/deeper": dir(),
            "/home/u/alpha/deeper/x": file("x"),
            "/home/u/link": Node(kind: .symlink, permissions: 0o777, modified: now, target: "/home/u/alpha"),
            "/home/u/dangling": Node(kind: .symlink, permissions: 0o777, modified: now, target: "/nowhere"),
            "/home/u/locked": dir(0o000),
        ])
        fs.chunkSize = 4
        return fs
    }

    private func model(_ fs: DemoFileSystem, failConnect: Error? = nil) -> FileBrowserModel {
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("clack-files-tests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: downloads) }
        var failure = failConnect
        return FileBrowserModel(connect: {
            if let error = failure {
                failure = nil
                throw error
            }
            return fs
        }, downloadsDirectory: downloads)
    }

    private func localFile(_ text: String, name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clack-files-up-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func waitFor(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Listing

    func testStartsAtTheLoginDirectoryFoldersFirstThenNaturalNameOrder() async {
        let browser = model(tree())
        await browser.start()
        XCTAssertEqual(browser.phase, .ready)
        XCTAssertEqual(browser.path, "/home/u")
        // Folders (incl. a link to one) first, then files; "file2" before "file10".
        XCTAssertEqual(browser.visibleEntries.map(\.name), ["alpha", "link", "locked", "Zeta", "dangling", "file2.txt", "file10.txt"])
        XCTAssertTrue(browser.isFolder(browser.visibleEntries[1]))
        XCTAssertFalse(browser.isFolder(browser.visibleEntries[4]), "a dangling link is not a folder")
    }

    func testFolderSearchFollowsNavigationAndHiddenPreference() async {
        let browser = model(tree())
        await browser.start()
        browser.query = " FILE "
        XCTAssertEqual(browser.visibleEntries.map(\.name), ["file2.txt", "file10.txt"])
        browser.showHidden = true
        XCTAssertTrue(browser.visibleEntries.contains { $0.name == ".profile" })
        await browser.refresh()
        await browser.navigate(to: "/home/u/locked")
        XCTAssertEqual(browser.query, " FILE ")
        await browser.navigate(to: "/home/u/alpha")
        XCTAssertEqual(browser.query, "")
        XCTAssertEqual(browser.visibleEntries.count, 2)
    }

    func testHiddenToggle() async {
        let browser = model(tree())
        await browser.start()
        XCTAssertFalse(browser.visibleEntries.contains { $0.isHidden })
        XCTAssertEqual(browser.hiddenCount, 2)
        browser.showHidden = true
        XCTAssertEqual(browser.visibleEntries.prefix(2).map(\.name), [".cache", "alpha"])
        XCTAssertTrue(browser.visibleEntries.contains { $0.name == ".profile" })
    }

    func testArrangeIsStableForEqualNames() {
        let entries = [RemoteFileEntry(name: "B", path: "/B", kind: .file), RemoteFileEntry(name: "b", path: "/b", kind: .file),
                       RemoteFileEntry(name: "a", path: "/a", kind: .directory)]
        let arranged = FileBrowserModel.arrange(entries, showHidden: false).map(\.name)
        XCTAssertEqual(arranged.first, "a", "the folder first")
        XCTAssertEqual(arranged, FileBrowserModel.arrange(entries.reversed(), showHidden: false).map(\.name),
                       "names differing only in case still sort the same way every time")
    }

    func testNavigateIntoUpAndBreadcrumbs() async {
        let browser = model(tree())
        await browser.start()
        let alpha = browser.visibleEntries.first { $0.name == "alpha" }!
        await browser.open(alpha)
        XCTAssertEqual(browser.path, "/home/u/alpha")
        XCTAssertEqual(browser.visibleEntries.map(\.name), ["deeper", "inner.txt"])
        XCTAssertEqual(browser.breadcrumbs.map(\.name), ["/", "home", "u", "alpha"])
        await browser.goUp()
        XCTAssertEqual(browser.path, "/home/u")
        await browser.navigate(to: "/")
        XCTAssertFalse(browser.canGoUp)
        await browser.goUp()
        XCTAssertEqual(browser.path, "/")
    }

    func testOpeningALinkToAFolderNavigates() async {
        let browser = model(tree())
        await browser.start()
        await browser.open(browser.visibleEntries.first { $0.name == "link" }!)
        XCTAssertEqual(browser.path, "/home/u/link")
        XCTAssertEqual(browser.visibleEntries.map(\.name), ["deeper", "inner.txt"])
    }

    func testAFolderWithoutPermissionKeepsYouWhereYouWereAndSaysWhy() async {
        let browser = model(tree())
        await browser.start()
        await browser.navigate(to: "/home/u/locked")
        XCTAssertEqual(browser.path, "/home/u")
        XCTAssertEqual(browser.phase, .ready)
        XCTAssertEqual(browser.notice?.text, "You don't have permission for \u{201C}locked\u{201D}.")
        XCTAssertTrue(browser.notice?.isError ?? false)
        // Moving on clears it.
        await browser.navigate(to: "/home/u/alpha")
        XCTAssertNil(browser.notice)
    }

    func testRefreshPicksUpChanges() async {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        fs.setNode("/home/u/new.txt", Node(kind: .file, content: Data(), permissions: 0o644, modified: Date()))
        XCTAssertFalse(browser.entries.contains { $0.name == "new.txt" })
        await browser.refresh()
        XCTAssertTrue(browser.entries.contains { $0.name == "new.txt" })
    }

    // MARK: Connection

    func testAFailedConnectShowsWhyAndRetryWorks() async {
        let browser = model(tree(), failConnect: TransportError.authFailed("Permission denied: the server rejected the key for u."))
        await browser.start()
        XCTAssertEqual(browser.phase, .failed("Authentication failed: Permission denied: the server rejected the key for u."))
        XCTAssertNil(browser.path)
        await browser.reconnect()
        XCTAssertEqual(browser.phase, .ready)
        XCTAssertEqual(browser.path, "/home/u")
    }

    func testADroppedConnectionIsLost() async {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        fs.dropConnection("Connection reset by peer")
        await browser.refresh()
        XCTAssertEqual(browser.phase, .lost("Connection reset by peer"))
        XCTAssertFalse(browser.isConnected)
        XCTAssertNil(browser.notice, "said by the phase, not a notice")
        XCTAssertFalse(browser.entries.isEmpty, "the last listing stays on screen, dimmed")
    }

    func testReconnectGoesBackToTheFolderYouWereIn() async {
        var current = tree()
        let browser = FileBrowserModel(connect: { current })
        await browser.start()
        await browser.navigate(to: "/home/u/alpha/deeper")
        current.dropConnection()
        await browser.refresh()
        XCTAssertEqual(browser.phase, .lost("The network connection was lost."))
        let old = current
        current = tree()
        await browser.reconnect()
        XCTAssertTrue(old.isClosed, "the dead connection was closed")
        XCTAssertEqual(browser.phase, .ready)
        XCTAssertEqual(browser.path, "/home/u/alpha/deeper")
        XCTAssertEqual(browser.entries.map(\.name), ["x"])
    }

    func testCloseClosesTheConnectionAndCancelsTransfers() async throws {
        let fs = tree()
        fs.chunkDelay = 0.05
        let browser = model(fs)
        await browser.start()
        let big = String(repeating: "z", count: 400)
        fs.setNode("/home/u/big", Node(kind: .file, content: Data(big.utf8), permissions: 0o644, modified: Date()))
        await browser.refresh()
        let id = browser.download(browser.entries.first { $0.name == "big" }!, for: .save)!
        try await waitFor("running") { browser.transfers.first?.completed ?? 0 > 0 }
        await browser.close()
        XCTAssertTrue(fs.isClosed)
        try await waitFor("cancelled") { browser.transfers.first { $0.id == id }?.state == .cancelled }
        XCTAssertNil(browser.handoff)
    }

    // MARK: Transfers

    func testDownloadReportsProgressThenHandsTheFileOff() async throws {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        let file = browser.entries.first { $0.name == "file10.txt" }!
        let id = try XCTUnwrap(browser.download(file, for: .share))
        XCTAssertEqual(browser.transfers.first?.state, .running)
        XCTAssertEqual(browser.transfers.first?.total, 3)
        try await waitFor("handoff") { browser.handoff != nil }
        let transfer = try XCTUnwrap(browser.transfers.first { $0.id == id })
        XCTAssertEqual(transfer.state, .done)
        XCTAssertEqual(transfer.completed, 3)
        XCTAssertEqual(transfer.fraction, 1)
        XCTAssertEqual(browser.handoff?.purpose, .share)
        XCTAssertEqual(browser.handoff?.url.lastPathComponent, "file10.txt")
        XCTAssertEqual(try String(contentsOf: browser.handoff!.url, encoding: .utf8), "ten")
        browser.clearFinishedTransfers()
        XCTAssertTrue(browser.transfers.isEmpty)
    }

    func testTappingAFileDownloadsItForPreview() async throws {
        let browser = model(tree())
        await browser.start()
        await browser.open(browser.entries.first { $0.name == "file2.txt" }!)
        XCTAssertEqual(browser.path, "/home/u", "a file doesn't navigate")
        try await waitFor("preview") { browser.handoff != nil }
        XCTAssertEqual(browser.handoff?.purpose, .preview)
    }

    func testCancellingADownloadMarksItAndLeavesNoFile() async throws {
        let fs = tree()
        fs.chunkDelay = 0.03
        fs.setNode("/home/u/slow.bin", Node(kind: .file, size: 4000, permissions: 0o644, modified: Date()))
        let browser = model(fs)
        await browser.start()
        let id = try XCTUnwrap(browser.download(browser.entries.first { $0.name == "slow.bin" }!, for: .save))
        try await waitFor("progress") { (browser.transfers.first?.completed ?? 0) > 0 }
        XCTAssertGreaterThan(browser.transfers.first?.fraction ?? 0, 0)
        XCTAssertLessThan(browser.transfers.first?.fraction ?? 1, 1)
        XCTAssertEqual(browser.activeTransfers.count, 1)
        browser.cancel(id)
        try await waitFor("cancelled") { browser.transfers.first?.state == .cancelled }
        XCTAssertTrue(browser.activeTransfers.isEmpty)
        XCTAssertNil(browser.handoff)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(browser.handoff, "nothing is handed off after a cancel")
    }

    func testUploadSeveralFilesThenTheListingShowsThem() async throws {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        let a = try localFile("first file", name: "a b.txt")
        let b = try localFile("second", name: "ü.txt")
        XCTAssertEqual(browser.conflicts(for: [a, b]), [])
        let ids = browser.upload([a, b])
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(browser.transfers.map(\.direction), [.upload, .upload])
        try await waitFor("uploads done") { browser.transfers.allSatisfy { $0.state == .done } }
        try await waitFor("listing refreshed") { browser.entries.contains { $0.name == "ü.txt" } }
        XCTAssertEqual(fs.node("/home/u/a b.txt")?.content, Data("first file".utf8))
        XCTAssertEqual(browser.transfers.first?.completed, 10)
        XCTAssertEqual(browser.conflicts(for: [a, try localFile("x", name: "file2.txt")]), ["a b.txt", "file2.txt"])
    }

    func testCancellingAnUploadRemovesThePartialRemoteFile() async throws {
        let fs = tree()
        fs.chunkDelay = 0.03
        let browser = model(fs)
        await browser.start()
        let local = try localFile(String(repeating: "u", count: 2000), name: "partial.bin")
        let id = try XCTUnwrap(browser.upload([local]).first)
        try await waitFor("progress") { (browser.transfers.first?.completed ?? 0) > 0 }
        XCTAssertNotNil(fs.node("/home/u/partial.bin"))
        browser.cancel(id)
        try await waitFor("cancelled") { browser.transfers.first?.state == .cancelled }
        try await waitFor("partial removed") { fs.node("/home/u/partial.bin") == nil }
    }

    func testClosingDuringAnUploadStillRemovesThePartialFile() async throws {
        let fs = tree()
        fs.chunkDelay = 0.03
        let browser = model(fs)
        await browser.start()
        browser.upload([try localFile(String(repeating: "c", count: 2000), name: "closing.bin")])
        try await waitFor("progress") { (browser.transfers.first?.completed ?? 0) > 0 }
        await browser.close()
        XCTAssertNil(fs.node("/home/u/closing.bin"), "cleaned up before the connection closed")
        XCTAssertTrue(fs.isClosed)
        XCTAssertEqual(browser.transfers.first?.state, .cancelled)
    }

    func testReplacementFailureCancellationAndSuccess() async throws {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        let file = try localFile("replacement", name: "file2.txt")
        let original = fs.node("/home/u/file2.txt")
        XCTAssertEqual(browser.upload([file, file]), [])
        for op in [DemoFileSystem.Operation.upload, .rename] {
            fs.failNext(op, with: .permissionDenied(path: nil, message: "Denied"))
            browser.upload([file], replacing: ["file2.txt"])
            try await waitFor("failed replacement") { browser.activeTransfers.isEmpty }
            XCTAssertEqual(fs.node("/home/u/file2.txt"), original)
        }
        fs.chunkDelay = 0.2
        browser.upload([file], replacing: ["file2.txt"])
        try await waitFor("partial") { (browser.transfers.last?.completed ?? 0) > 0 }
        browser.cancelAllTransfers()
        try await waitFor("cancelled") { browser.activeTransfers.isEmpty }
        XCTAssertEqual(fs.node("/home/u/file2.txt"), original)
        fs.chunkDelay = 0
        browser.upload([file], replacing: ["file2.txt"])
        try await waitFor("published") { browser.transfers.last?.state == .done }
        XCTAssertEqual(fs.node("/home/u/file2.txt")?.content, Data("replacement".utf8))
        XCTAssertEqual(fs.node("/home/u/file2.txt")?.permissions, original?.permissions)
        let listed = try await fs.list("/home/u")
        XCTAssertFalse(listed.contains { $0.name.hasPrefix(".clack-") })
    }

    func testAFailedUploadSaysWhy() async throws {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        fs.failNext(.upload, with: .permissionDenied(path: "/home/u/a.txt", message: "Permission denied"))
        browser.upload([try localFile("a", name: "a.txt")])
        try await waitFor("failed") { browser.transfers.first.map { !$0.isRunning } ?? false }
        XCTAssertEqual(browser.transfers.first?.state, .failed("You don't have permission for \u{201C}a.txt\u{201D}."))
        XCTAssertEqual(browser.phase, .ready, "a refused file is not a lost connection")
    }

    func testAConnectionDroppedDuringATransferFailsItAndMarksTheSessionLost() async throws {
        let fs = tree()
        fs.chunkDelay = 0.03
        fs.setNode("/home/u/slow.bin", Node(kind: .file, size: 4000, permissions: 0o644, modified: Date()))
        let browser = model(fs)
        await browser.start()
        browser.download(browser.entries.first { $0.name == "slow.bin" }!, for: .save)
        try await waitFor("progress") { (browser.transfers.first?.completed ?? 0) > 0 }
        fs.dropConnection("Connection reset by peer")
        try await waitFor("failed") { browser.transfers.first.map { !$0.isRunning } ?? false }
        XCTAssertEqual(browser.transfers.first?.state, .failed("Connection reset by peer"))
        XCTAssertEqual(browser.phase, .lost("Connection reset by peer"))
    }

    // MARK: Mutations

    func testNewFolderRenameAndDelete() async {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        let created = await browser.makeFolder(named: "  new folder ")
        XCTAssertTrue(created)
        XCTAssertNotNil(fs.node("/home/u/new folder"))
        XCTAssertTrue(browser.entries.contains { $0.name == "new folder" })

        let file = browser.entries.first { $0.name == "file2.txt" }!
        let renamed = await browser.rename(file, to: "two.txt")
        XCTAssertTrue(renamed)
        XCTAssertNil(fs.node("/home/u/file2.txt"))
        XCTAssertTrue(browser.entries.contains { $0.name == "two.txt" })

        // A folder goes with everything in it.
        let alpha = browser.entries.first { $0.name == "alpha" }!
        let deleted = await browser.delete(alpha)
        XCTAssertTrue(deleted)
        XCTAssertFalse(fs.paths.contains { $0.hasPrefix("/home/u/alpha") })
        XCTAssertFalse(browser.entries.contains { $0.name == "alpha" })

        let plain = browser.entries.first { $0.name == "file10.txt" }!
        let removed = await browser.delete(plain)
        XCTAssertTrue(removed)
        XCTAssertNil(fs.node("/home/u/file10.txt"))
    }

    func testNameProblems() async {
        let browser = model(tree())
        await browser.start()
        XCTAssertEqual(browser.nameProblem("   "), "Type a name.")
        XCTAssertEqual(browser.nameProblem("a/b"), "A name can't contain \u{201C}/\u{201D}.")
        XCTAssertEqual(browser.nameProblem(".."), "\u{201C}..\u{201D} is reserved.")
        XCTAssertEqual(browser.nameProblem("alpha"), "Something called \u{201C}alpha\u{201D} is already here.")
        XCTAssertNil(browser.nameProblem("alpha", excluding: "alpha"), "renaming to its own name is fine")
        XCTAssertNil(browser.nameProblem("fresh"))
        let refused = await browser.makeFolder(named: "alpha")
        XCTAssertFalse(refused)
    }

    func testAServerRefusalShowsANotice() async {
        let fs = tree()
        let browser = model(fs)
        await browser.start()
        fs.failNext(.makeDirectory, with: .failure(path: "/home/u/x", message: "Disk quota exceeded"))
        let made = await browser.makeFolder(named: "x")
        XCTAssertFalse(made)
        XCTAssertEqual(browser.notice?.text, "\u{201C}x\u{201D}: Disk quota exceeded.")
        XCTAssertEqual(browser.phase, .ready)
    }

    // MARK: Words

    func testErrorWords() {
        XCTAssertEqual(FileBrowserModel.describe(SFTPError.noSuchFile(path: "/a/b c", message: "No such file")),
                       "\u{201C}b c\u{201D} isn't there any more.")
        XCTAssertEqual(FileBrowserModel.describe(TransportError.hostKeyRejected),
                       "Host key not trusted, so the connection was not made.")
        XCTAssertTrue(FileBrowserModel.isConnectionError(SFTPError.closed))
        XCTAssertFalse(FileBrowserModel.isConnectionError(SFTPError.failure(path: nil, message: "x")))
    }

    func testFileRowWords() {
        let now = Date()
        XCTAssertEqual(ModifiedText.describe(now.addingTimeInterval(-300), now: now), "5 min ago")
        XCTAssertEqual(FileSymbols.symbol(for: "a.TAR.GZ"), "archivebox")
        XCTAssertEqual(FileSymbols.symbol(for: "photo.heic"), "photo")
        XCTAssertEqual(FileSymbols.symbol(for: "noext"), "doc")
        XCTAssertFalse(FileSizeText.describe(1_500_000).isEmpty)
    }

    func testTheDemoTreeLooksLivedIn() async throws {
        let demo = DemoFileSystem.sample()
        let home = try await demo.realPath(".")
        let entries = try await demo.list(home)
        XCTAssertGreaterThan(entries.count, 8)
        XCTAssertTrue(entries.contains { $0.kind == .symlink })
        XCTAssertTrue(entries.contains { $0.isHidden })
        XCTAssertTrue(entries.contains { $0.kind == .directory })
    }
}

/// The Files entry point reuses the terminal's sign-in: credential prompt, host key
/// trust, the retry after a rejected password.
@MainActor
final class FilesSignInTests: XCTestCase {
    func testFilesUseTheHostConnectorSignInAndIgnoreMosh() async throws {
        let host = HostProfile(name: "box", hostname: "box.example.net", username: "u", auth: .password, carrier: .mosh)
        let credentials = InMemoryCredentials(passwords: [host.id: "saved"])
        let knownHosts = KnownHostsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let seen = OpenLog()
        let controller = FileBrowserController(target: .host(host), open: { profile, credential, known, validate in
            seen.record(profile, credential)
            let trusted = await validate(HostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:test"), known)
            guard trusted else { throw TransportError.hostKeyRejected }
            guard case .password("right") = credential else {
                throw TransportError.authFailed("Permission denied: the server rejected the password for u.")
            }
            return DemoFileSystem.sample()
        }, credentials: credentials, knownHosts: knownHosts)

        let starting = Task { await controller.model.start() }
        // New host key: the same trust prompt as a terminal connection.
        try await waitUntilMain { controller.hostKeyPrompter.request != nil }
        XCTAssertEqual(controller.hostKeyPrompter.request?.endpoint, "box.example.net")
        controller.hostKeyPrompter.answer(true)
        // The saved password is wrong: asked again, with the reason.
        try await waitUntilMain { controller.credentialPrompter.request != nil }
        XCTAssertEqual(controller.credentialPrompter.request?.kind, .password)
        XCTAssertNotNil(controller.credentialPrompter.request?.failure)
        controller.credentialPrompter.answer(CredentialAnswer(secret: "right", save: false))
        await starting.value
        XCTAssertEqual(controller.model.phase, .ready)
        XCTAssertEqual(controller.model.path, "/home/demo")
        XCTAssertEqual(seen.count, 2)
        XCTAssertNotNil(knownHosts.key(hostname: "box.example.net", port: 22), "the accepted key was remembered")
        await controller.close()
    }

    private func waitUntilMain(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

final class OpenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(HostProfile, Credential)] = []
    func record(_ host: HostProfile, _ credential: Credential) { lock.withLock { calls.append((host, credential)) } }
    var count: Int { lock.withLock { calls.count } }
}
