import CryptoKit
import Foundation
import ClackTransport
import XCTest
@testable import ClackSFTP

/// Against a real OpenSSH sftp-server, from the same env vars as the ClackSSH
/// integration tests (never hardcode a host, user or key path here):
///   CLACK_TEST_HOST, CLACK_TEST_USER, CLACK_TEST_KEY, CLACK_TEST_PORT (default 22),
///   CLACK_TEST_KEY_PASSPHRASE (if the key is encrypted)
/// Skipped when they are unset. Every test works inside a fresh directory it creates
/// under the remote /tmp (or $CLACK_TEST_SFTP_ROOT) and removes it afterwards.
final class SFTPIntegrationTests: XCTestCase {
    private struct Server {
        let profile: HostProfile
        let credential: Credential
    }

    private func server() throws -> Server {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["CLACK_TEST_HOST"], !host.isEmpty, let user = env["CLACK_TEST_USER"], !user.isEmpty else {
            throw XCTSkip("set CLACK_TEST_HOST and CLACK_TEST_USER to run SFTP integration tests")
        }
        guard let keyPath = env["CLACK_TEST_KEY"].flatMap({ $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }) else {
            throw XCTSkip("set CLACK_TEST_KEY to run SFTP integration tests")
        }
        let port = env["CLACK_TEST_PORT"].flatMap(Int.init) ?? 22
        let text = try String(contentsOfFile: keyPath, encoding: .utf8)
        return Server(profile: HostProfile(name: "test", hostname: host, port: port, username: user, auth: .password),
                      credential: .privateKey(openSSH: text, passphrase: env["CLACK_TEST_KEY_PASSPHRASE"]))
    }

    /// A connected client and a fresh remote directory, removed at teardown.
    private func session(window: Int = 32) async throws -> (SFTPClient, String) {
        let server = try server()
        let sftp = try await withDeadline(30, "connect") {
            try await SFTPClient.connect(host: server.profile, credential: server.credential, knownHostKey: nil,
                                         validateHostKey: { _, _ in true },
                                         transferOptions: SFTPTransferOptions(window: window))
        }
        let base = ProcessInfo.processInfo.environment["CLACK_TEST_SFTP_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        let root = RemotePath.join(try await sftp.realPath(base), "clack-sftp-test-\(UUID().uuidString)")
        try await sftp.makeDirectory(root)
        addTeardownBlock {
            // A test that lost its connection still cleans up, over a new one.
            var cleaner: SFTPClient = sftp
            if !sftp.isOpen, let fresh = try? await SFTPClient.connect(
                host: server.profile, credential: server.credential, knownHostKey: nil, validateHostKey: { _, _ in true }) {
                cleaner = fresh
            }
            // Restore anything a test locked, then remove the whole tree.
            if let entries = try? await cleaner.list(root) {
                for entry in entries where entry.kind == .directory {
                    try? await cleaner.setPermissions(entry.path, 0o755)
                }
            }
            try? await cleaner.removeTree(root)
            let left = (try? await cleaner.exists(root)) ?? true
            XCTAssertFalse(left, "the test directory was removed")
            await cleaner.close()
            await sftp.close()
        }
        return (sftp, root)
    }

    private func localTemp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clack-sftp-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func randomFile(_ bytes: Int, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("random-\(bytes)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var left = bytes
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while left > 0 {
            let n = min(left, buffer.count)
            arc4random_buf(&buffer, n)
            try handle.write(contentsOf: Data(buffer[0..<n]))
            left -= n
        }
        try handle.close()
        return url
    }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Tests

    func testSafeReplacementAndExclusiveCreation() async throws {
        let (sftp, root) = try await session()
        let dir = try localTemp()
        let file = try randomFile(4096, in: dir)
        let destination = RemotePath.join(root, "replace")
        _ = try await sftp.uploadFile(from: file, to: destination, replacing: false)
        try await sftp.setPermissions(destination, 0o600)
        try Data("new".utf8).write(to: file)
        do {
            _ = try await sftp.uploadFile(from: file, to: destination, replacing: false)
            XCTFail("An unconfirmed upload must not overwrite a file")
        } catch is SFTPError {}
        let before = try await sftp.stat(destination)
        XCTAssertEqual(before.size, 4096)
        _ = try await sftp.uploadFile(from: file, to: destination, replacing: true)
        let after = try await sftp.stat(destination)
        XCTAssertEqual(after.size, 3)
        XCTAssertEqual(after.permissions.map { $0 & 0o777 }, 0o600)
        let entries = try await sftp.list(root)
        XCTAssertEqual(entries.map(\.name), ["replace"])
    }

    func testHandshakeAndHome() async throws {
        let (sftp, root) = try await session()
        XCTAssertEqual(sftp.serverVersion, 3)
        XCTAssertTrue(sftp.supportsPosixRename, "OpenSSH advertises posix-rename@openssh.com")
        let home = try await sftp.realPath(".")
        XCTAssertTrue(home.hasPrefix("/"), home)
        let entries = try await sftp.list(root)
        XCTAssertTrue(entries.isEmpty)
    }

    func testListingKindsSizesAndModes() async throws {
        let (sftp, root) = try await session()
        let local = try localTemp()
        let file = try randomFile(1234, in: local)
        try await sftp.upload(from: file, to: RemotePath.join(root, "file.bin"), progress: nil)
        try await sftp.makeDirectory(RemotePath.join(root, "sub"))
        try await sftp.setPermissions(RemotePath.join(root, "file.bin"), 0o640)
        let before = Date().addingTimeInterval(-120)
        let entries = try await sftp.list(root).sorted { $0.name < $1.name }
        XCTAssertEqual(entries.map(\.name), ["file.bin", "sub"])
        XCTAssertEqual(entries[0].kind, .file)
        XCTAssertEqual(entries[0].size, 1234)
        XCTAssertEqual(entries[0].permissions, 0o640)
        XCTAssertGreaterThan(entries[0].modified ?? .distantPast, before)
        XCTAssertEqual(entries[1].kind, .directory)
        XCTAssertEqual(sftp.openHandleCount, 0)
    }

    func testMultiMegabyteRoundTripMatchesChecksum() async throws {
        let (sftp, root) = try await session()
        let local = try localTemp()
        let source = try randomFile(6 * 1024 * 1024 + 4321, in: local)
        let remote = RemotePath.join(root, "big.bin")
        let up = ProgressLog()
        let sent = try await withDeadline(120, "upload") {
            try await sftp.upload(from: source, to: remote) { up.add($0) }
        }
        XCTAssertEqual(sent, 6 * 1024 * 1024 + 4321)
        XCTAssertEqual(up.values.last?.completed, sent)
        let remoteSize = try await sftp.stat(remote).size
        XCTAssertEqual(remoteSize, sent)

        let back = local.appendingPathComponent("back.bin")
        let down = ProgressLog()
        let received = try await withDeadline(120, "download") {
            try await sftp.download(remote, to: back) { down.add($0) }
        }
        XCTAssertEqual(received, sent)
        XCTAssertEqual(down.values.last, TransferProgress(completed: sent, total: sent))
        XCTAssertEqual(try sha256(back), try sha256(source))
        XCTAssertGreaterThan(sftp.peakOutstanding, 1, "requests were pipelined")
        XCTAssertLessThanOrEqual(sftp.peakOutstanding, 32)
        XCTAssertEqual(sftp.openHandleCount, 0)
    }

    func testRenameMkdirRmdirRemove() async throws {
        let (sftp, root) = try await session()
        let local = try localTemp()
        let a = RemotePath.join(root, "a.txt"), b = RemotePath.join(root, "b.txt")
        try await sftp.upload(from: try randomFile(10, in: local), to: a, progress: nil)
        try await sftp.upload(from: try randomFile(20, in: local), to: b, progress: nil)
        // posix-rename replaces an existing target.
        try await sftp.rename(a, to: b)
        let aExists = try await sftp.exists(a)
        XCTAssertFalse(aExists)
        let size = try await sftp.stat(b).size
        XCTAssertEqual(size, 10)

        let dir = RemotePath.join(root, "dir")
        try await sftp.makeDirectory(dir)
        do {
            try await sftp.makeDirectory(dir)
            XCTFail("exists")
        } catch SFTPError.failure {}
        try await sftp.rename(b, to: RemotePath.join(dir, "moved.txt"))
        do {
            try await sftp.removeDirectory(dir)
            XCTFail("not empty")
        } catch SFTPError.failure {}
        try await sftp.removeFile(RemotePath.join(dir, "moved.txt"))
        try await sftp.removeDirectory(dir)
        let left = try await sftp.list(root)
        XCTAssertTrue(left.isEmpty)
    }

    func testErrorsNoSuchFileAndPermissionDenied() async throws {
        let (sftp, root) = try await session()
        let missing = RemotePath.join(root, "missing")
        do {
            _ = try await sftp.stat(missing)
            XCTFail()
        } catch let error as SFTPError {
            guard case .noSuchFile(let path, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(path, missing)
        }
        do {
            try await sftp.removeFile(missing)
            XCTFail()
        } catch SFTPError.noSuchFile {}
        let local = try localTemp()
        let target = local.appendingPathComponent("never")
        do {
            try await sftp.download(missing, to: target, progress: nil)
            XCTFail()
        } catch SFTPError.noSuchFile {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        // A directory we own but made read-only: writing inside is refused. (Skipped
        // for root, who can write anywhere.)
        let locked = RemotePath.join(root, "locked")
        try await sftp.makeDirectory(locked)
        try await sftp.setPermissions(locked, 0o500)
        do {
            try await sftp.upload(from: try randomFile(5, in: local), to: RemotePath.join(locked, "x"), progress: nil)
            if ProcessInfo.processInfo.environment["CLACK_TEST_USER"] != "root" { XCTFail("should be refused") }
        } catch let error as SFTPError {
            guard case .permissionDenied = error else { return XCTFail("\(error)") }
        }
        do {
            try await sftp.makeDirectory(RemotePath.join(locked, "y"))
            if ProcessInfo.processInfo.environment["CLACK_TEST_USER"] != "root" { XCTFail("should be refused") }
        } catch SFTPError.permissionDenied {}
        try await sftp.setPermissions(locked, 0o755)
        XCTAssertEqual(sftp.openHandleCount, 0)
    }

    func testUnicodeAndSpaceFilenames() async throws {
        let (sftp, root) = try await session()
        let local = try localTemp()
        let names = ["with space.txt", "naïve ü 日本語 🦆.txt", " leading and trailing ", "dir with space"]
        let source = try randomFile(3000, in: local)
        for name in names.dropLast() {
            try await sftp.upload(from: source, to: RemotePath.join(root, name), progress: nil)
        }
        try await sftp.makeDirectory(RemotePath.join(root, names.last!))
        let listed = Set(try await sftp.list(root).map(\.name))
        XCTAssertEqual(listed, Set(names))
        let back = local.appendingPathComponent("back")
        try await sftp.download(RemotePath.join(root, names[1]), to: back, progress: nil)
        XCTAssertEqual(try sha256(back), try sha256(source))
        try await sftp.rename(RemotePath.join(root, names[1]), to: RemotePath.join(RemotePath.join(root, names.last!), "ü.txt"))
        let inner = try await sftp.list(RemotePath.join(root, names.last!)).map(\.name)
        XCTAssertEqual(inner, ["ü.txt"])
    }

    func testCancellingTransfersMidwayClosesHandlesAndKeepsTheSession() async throws {
        let (sftp, root) = try await session(window: 4)
        let local = try localTemp()
        let source = try randomFile(24 * 1024 * 1024, in: local)
        let remote = RemotePath.join(root, "cancel.bin")

        let up = ProgressLog()
        let upload = Task { try await sftp.upload(from: source, to: remote) { up.add($0) } }
        try await waitUntil("upload started", timeout: 60) { (up.values.last?.completed ?? 0) > 256 * 1024 }
        upload.cancel()
        do {
            _ = try await upload.value
            // A very fast link could finish first; then there is nothing to check.
            throw XCTSkip("upload finished before it could be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(sftp.openHandleCount, 0)
        let partial = try await sftp.stat(remote).size ?? 0
        XCTAssertLessThan(partial, 24 * 1024 * 1024)

        // Full file for the download half.
        _ = try await withDeadline(300, "upload") { try await sftp.upload(from: source, to: remote, progress: nil) }
        let target = local.appendingPathComponent("cancel-down")
        let down = ProgressLog()
        let download = Task { try await sftp.download(remote, to: target) { down.add($0) } }
        try await waitUntil("download started", timeout: 60) { (down.values.last?.completed ?? 0) > 256 * 1024 }
        download.cancel()
        do {
            _ = try await download.value
            throw XCTSkip("download finished before it could be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(sftp.openHandleCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "partial download removed")

        // Abandoned replies are dropped and the session still works.
        let names = try await sftp.list(root).map(\.name)
        XCTAssertEqual(names, ["cancel.bin"])
    }
}

func withDeadline<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw WaitTimedOut(what: what)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
