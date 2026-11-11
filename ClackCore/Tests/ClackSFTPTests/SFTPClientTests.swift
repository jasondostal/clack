import Foundation
import XCTest
@testable import ClackSFTP

/// The client against the in-memory server: request matching, pipelining, short
/// reads, cancellation and dropped connections, with no network.
final class SFTPClientTests: XCTestCase {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sftp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        return Data(bytes)
    }

    private func client(_ server: FakeSFTPServer, chunk: Int = 32 * 1024, window: Int = 16) async throws -> SFTPClient {
        try await SFTPClient.start(over: server, transferOptions: SFTPTransferOptions(chunkSize: chunk, window: window))
    }

    func testHandshakeReadsVersionAndExtensions() async throws {
        let sftp = try await client(FakeSFTPServer())
        XCTAssertEqual(sftp.serverVersion, 3)
        XCTAssertTrue(sftp.supportsPosixRename)
        let home = try await sftp.realPath(".")
        XCTAssertEqual(home, "/home/me")
    }

    func testListingSkipsDotEntriesAcrossSeveralReplies() async throws {
        let server = FakeSFTPServer(files: ["/home/me/a.txt": Data("hello".utf8), "/home/me/.hidden": Data()])
        server.withState {
            $0.nodes["/home/me/dir"] = .init(kind: .directory, permissions: 0o750)
            $0.nodes["/home/me/link"] = .init(kind: .symlink, permissions: 0o777, target: "/home/me/a.txt")
            $0.readdirBatch = 1
        }
        let sftp = try await client(server)
        let entries = try await sftp.list("/home/me").sorted { $0.name < $1.name }
        XCTAssertEqual(entries.map(\.name), [".hidden", "a.txt", "dir", "link"])
        XCTAssertEqual(entries.map(\.kind), [.file, .file, .directory, .symlink])
        XCTAssertEqual(entries[1].size, 5)
        XCTAssertEqual(entries[1].path, "/home/me/a.txt")
        XCTAssertEqual(entries[2].permissions, 0o750)
        XCTAssertEqual(entries[1].modified, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(entries[0].isHidden)
        XCTAssertEqual(sftp.openHandleCount, 0)
        XCTAssertEqual(server.openHandles, 0, "the directory handle was closed")
        let target = try await sftp.readLink("/home/me/link")
        XCTAssertEqual(target, "/home/me/a.txt")
        let followed = try await sftp.stat("/home/me/link")
        XCTAssertEqual(followed.kind, .file)
        let itself = try await sftp.lstat("/home/me/link")
        XCTAssertEqual(itself.kind, .symlink)
    }

    func testDownloadIsPipelinedWithABoundedWindow() async throws {
        let content = random(1_000_000 + 123)
        let server = FakeSFTPServer(files: ["/f": content])
        // Replies wait until the client has the whole window out, so the peak is exact.
        server.withState { $0.holdAfterTransferRequests = 0 }
        let sftp = try await client(server, chunk: 32 * 1024, window: 8)
        let local = try temp().appendingPathComponent("f")
        let seen = ProgressLog()
        let transfer = Task { try await sftp.download("/f", to: local) { seen.add($0) } }
        try await waitUntil("the window is full") { sftp.outstanding == 8 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sftp.outstanding, 8, "no more than the window while nothing comes back")
        server.release()
        let count = try await transfer.value
        XCTAssertEqual(count, UInt64(content.count))
        XCTAssertEqual(try Data(contentsOf: local), content)
        XCTAssertEqual(sftp.peakOutstanding, 8, "the window filled but never overflowed")
        XCTAssertEqual(sftp.openHandleCount, 0)
        XCTAssertEqual(server.openHandles, 0)
        let values = seen.values
        XCTAssertEqual(values.first, TransferProgress(completed: 0, total: UInt64(content.count)))
        XCTAssertEqual(values.last, TransferProgress(completed: UInt64(content.count), total: UInt64(content.count)))
        XCTAssertEqual(values.map(\.completed), values.map(\.completed).sorted(), "progress only goes up")
    }

    func testShortReadsAndOutOfOrderRepliesStillGiveTheExactFile() async throws {
        let content = random(300_001)
        let server = FakeSFTPServer(files: ["/f": content])
        server.withState {
            $0.maxReadReply = 10_000
            $0.reverseBatch = 3
        }
        let sftp = try await client(server, chunk: 32 * 1024, window: 6)
        let local = try temp().appendingPathComponent("f")
        try await sftp.download("/f", to: local, progress: nil)
        XCTAssertEqual(try Data(contentsOf: local), content)
    }

    func testEmptyFileDownloads() async throws {
        let server = FakeSFTPServer(files: ["/empty": Data()])
        let sftp = try await client(server)
        let local = try temp().appendingPathComponent("e")
        let count = try await sftp.download("/empty", to: local, progress: nil)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(try Data(contentsOf: local), Data())
    }

    func testUploadIsPipelinedAndExact() async throws {
        let content = random(777_777)
        let server = FakeSFTPServer()
        server.withState { $0.holdAfterTransferRequests = 0 }
        let sftp = try await client(server, chunk: 16 * 1024, window: 5)
        let local = try temp().appendingPathComponent("up")
        try content.write(to: local)
        let seen = ProgressLog()
        let transfer = Task { try await sftp.upload(from: local, to: "/home/me/up", progress: { seen.add($0) }) }
        try await waitUntil("the window is full") { sftp.outstanding == 5 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sftp.outstanding, 5)
        server.release()
        let count = try await transfer.value
        XCTAssertEqual(count, UInt64(content.count))
        XCTAssertEqual(server.file("/home/me/up"), content)
        XCTAssertEqual(sftp.peakOutstanding, 5)
        XCTAssertEqual(server.openHandles, 0)
        XCTAssertEqual(seen.values.last?.completed, UInt64(content.count))
        XCTAssertEqual(seen.values.last?.total, UInt64(content.count))
    }

    func testMutations() async throws {
        let server = FakeSFTPServer(files: ["/home/me/a": Data("A".utf8), "/home/me/b": Data("B".utf8)])
        let sftp = try await client(server)
        try await sftp.makeDirectory("/home/me/new dir")
        try await sftp.rename("/home/me/a", to: "/home/me/new dir/a2")
        XCTAssertEqual(server.file("/home/me/new dir/a2"), Data("A".utf8))
        try await sftp.setPermissions("/home/me/b", 0o600)
        let attrs = try await sftp.stat("/home/me/b")
        XCTAssertEqual(attrs.permissions.map { $0 & 0o7777 }, 0o600)
        try await sftp.removeFile("/home/me/b")
        let gone = try await sftp.exists("/home/me/b")
        XCTAssertFalse(gone)
        do {
            try await sftp.removeDirectory("/home/me/new dir")
            XCTFail("not empty")
        } catch SFTPError.failure(let path, let message) {
            XCTAssertEqual(path, "/home/me/new dir")
            XCTAssertEqual(message, "Directory not empty")
        }
        try await sftp.removeTree("/home/me/new dir")
        let dirGone = try await sftp.exists("/home/me/new dir")
        XCTAssertFalse(dirGone)
        XCTAssertEqual(server.withState { $0.renameKinds }, ["posix-rename"])
    }

    func testPlainRenameWithoutTheOpenSSHExtension() async throws {
        let server = FakeSFTPServer(files: ["/home/me/a": Data()])
        server.withState { $0.extensions = [:] }
        let sftp = try await client(server)
        XCTAssertFalse(sftp.supportsPosixRename)
        try await sftp.rename("/home/me/a", to: "/home/me/b")
        XCTAssertEqual(server.withState { $0.renameKinds }, ["rename"])
    }

    func testStatusErrorsAreTypedAndNameThePath() async throws {
        let server = FakeSFTPServer()
        server.withState { $0.nodes["/locked"] = .init(kind: .directory, permissions: 0o000) }
        let sftp = try await client(server)
        do {
            _ = try await sftp.stat("/nope")
            XCTFail()
        } catch let error as SFTPError {
            XCTAssertEqual(error, .noSuchFile(path: "/nope", message: "No such file"))
        }
        do {
            _ = try await sftp.list("/locked")
            XCTFail()
        } catch let error as SFTPError {
            XCTAssertEqual(error, .permissionDenied(path: "/locked", message: "Permission denied"))
        }
        let local = try temp().appendingPathComponent("missing")
        do {
            try await sftp.download("/nope", to: local, progress: nil)
            XCTFail()
        } catch SFTPError.noSuchFile {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path), "nothing created for a failed open")
        // The session is still fine after errors.
        let home = try await sftp.realPath(".")
        XCTAssertEqual(home, "/home/me")
    }

    func testCancellingADownloadStopsReadsClosesTheHandleAndRemovesThePartialFile() async throws {
        let content = random(2_000_000)
        let server = FakeSFTPServer(files: ["/big": content])
        server.withState { $0.holdAfterTransferRequests = 12 }
        let sftp = try await client(server, chunk: 32 * 1024, window: 4)
        let local = try temp().appendingPathComponent("big")
        let seen = ProgressLog()
        let task = Task { try await sftp.download("/big", to: local) { seen.add($0) } }
        try await waitUntil("some chunks arrived") { (seen.values.last?.completed ?? 0) >= 8 * 32 * 1024 }
        try await waitUntil("the server is holding replies") { sftp.outstanding == 4 }
        let readsAtCancel = server.types().filter { $0 == SFTPPacketType.read.rawValue }.count
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("should be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(sftp.openHandleCount, 0)
        try await waitUntil("the server saw CLOSE") { server.openHandles == 0 }
        let types = server.types()
        XCTAssertEqual(types.filter { $0 == SFTPPacketType.read.rawValue }.count, readsAtCancel, "no READ after cancelling")
        XCTAssertEqual(types.last, SFTPPacketType.close.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        // Late replies to the abandoned reads are dropped; the session goes on.
        let entries = try await sftp.list("/")
        XCTAssertTrue(entries.contains { $0.name == "big" })
    }

    func testCancellingAnUploadStopsWritesAndClosesTheHandle() async throws {
        let content = random(3_000_000)
        let server = FakeSFTPServer()
        server.withState { $0.holdAfterTransferRequests = 10 }
        let sftp = try await client(server, chunk: 32 * 1024, window: 4)
        let local = try temp().appendingPathComponent("up")
        try content.write(to: local)
        let task = Task { try await sftp.upload(from: local, to: "/home/me/up", progress: nil) }
        try await waitUntil("the server is holding replies") { sftp.outstanding == 4 }
        let writesAtCancel = server.types().filter { $0 == SFTPPacketType.write.rawValue }.count
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("should be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(sftp.openHandleCount, 0)
        try await waitUntil("the server saw CLOSE") { server.openHandles == 0 }
        XCTAssertEqual(server.types().filter { $0 == SFTPPacketType.write.rawValue }.count, writesAtCancel)
        XCTAssertLessThan(server.file("/home/me/up")?.count ?? 0, content.count)
    }

    func testADroppedConnectionFailsEveryPendingRequestAndLaterOnes() async throws {
        let server = FakeSFTPServer(files: ["/big": random(1_000_000)])
        server.withState { $0.holdAfterTransferRequests = 2 }
        let sftp = try await client(server, window: 4)
        let local = try temp().appendingPathComponent("big")
        let transfer = Task { try await sftp.download("/big", to: local, progress: nil) }
        try await waitUntil("reads pending") { sftp.outstanding == 4 }
        server.drop()
        do {
            _ = try await transfer.value
            XCTFail("should fail")
        } catch SFTPError.connectionLost(let message) {
            XCTAssertTrue(message.contains("network went away"), message)
        }
        XCTAssertFalse(sftp.isOpen)
        XCTAssertEqual(sftp.outstanding, 0)
        do {
            _ = try await sftp.realPath(".")
            XCTFail("closed")
        } catch SFTPError.connectionLost {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
    }

    func testDropWhileWaitingForAPlainReply() async throws {
        let server = FakeSFTPServer()
        server.withState { $0.dropAtRequest = 2 }
        let sftp = try await client(server)
        do {
            _ = try await sftp.list("/home/me")
            XCTFail()
        } catch SFTPError.connectionLost {}
    }

    func testCloseFailsLaterCalls() async throws {
        let sftp = try await client(FakeSFTPServer())
        await sftp.close()
        do {
            _ = try await sftp.realPath(".")
            XCTFail()
        } catch let error as SFTPError {
            XCTAssertEqual(error, .closed)
        }
    }

    func testManyConcurrentCallsAreMatchedById() async throws {
        var files: [String: Data] = [:]
        for i in 0..<40 { files["/home/me/f\(i)"] = Data(count: i) }
        let server = FakeSFTPServer(files: files)
        server.withState { $0.reverseBatch = 5 }
        let sftp = try await client(server)
        try await withThrowingTaskGroup(of: (Int, UInt64?).self) { group in
            for i in 0..<40 {
                group.addTask { (i, try await sftp.stat("/home/me/f\(i)").size) }
            }
            for try await (i, size) in group {
                XCTAssertEqual(size, UInt64(i))
            }
        }
    }

    func testGarbageFromTheServerFailsTheSession() async throws {
        let channel = ScriptedChannel()
        let starting = Task { try await SFTPClient.start(over: channel) }
        try await waitUntil("INIT sent") { channel.sent.count == 1 }
        channel.reply(SFTPResponse.version(3, extensions: [:]).encode())
        let sftp = try await starting.value
        let pending = Task { try await sftp.realPath(".") }
        try await waitUntil("REALPATH sent") { channel.sent.count == 2 }
        channel.reply(Data([0, 0, 0, 2, 0xEE, 0]))
        do {
            _ = try await pending.value
            XCTFail()
        } catch SFTPError.protocolViolation {}
        XCTAssertTrue(channel.closed)
    }

    func testOldServerVersionIsRefused() async throws {
        let channel = ScriptedChannel()
        let starting = Task { try await SFTPClient.start(over: channel) }
        try await waitUntil("INIT sent") { channel.sent.count == 1 }
        channel.reply(SFTPResponse.version(2, extensions: [:]).encode())
        do {
            _ = try await starting.value
            XCTFail()
        } catch SFTPError.protocolViolation(let message) {
            XCTAssertTrue(message.contains("version 2"), message)
        }
    }
}

// MARK: - Helpers

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TransferProgress] = []
    func add(_ value: TransferProgress) { lock.withLock { stored.append(value) } }
    var values: [TransferProgress] { lock.withLock { stored } }
}

/// A channel the test answers by hand.
final class ScriptedChannel: SFTPByteChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var onData: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var _sent: [Data] = []
    private var _closed = false

    var sent: [Data] { lock.withLock { _sent } }
    var closed: Bool { lock.withLock { _closed } }

    func start(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        lock.withLock { self.onData = onData; self.onClose = onClose }
    }
    func send(_ data: Data) { lock.withLock { _sent.append(data) } }
    func close() {
        let callback: (@Sendable (Error?) -> Void)? = lock.withLock {
            guard !_closed else { return nil }
            _closed = true
            return onClose
        }
        DispatchQueue.global().async { callback?(nil) }
    }
    func reply(_ data: Data) {
        let callback = lock.withLock { onData }
        callback?(data)
    }
}

struct WaitTimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

func waitUntil(_ what: String, timeout: Double = 10, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { throw WaitTimedOut(what: what) }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}
