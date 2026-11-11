import Foundation
import ClackSSH
import ClackTransport
import XCTest
@testable import ClackSFTP

/// Files through a jump host: SFTP to a throwaway sshd reached through another one.
final class SFTPJumpTests: XCTestCase {
    func testSFTPThroughAJumpHost() async throws {
        let jumpServer = try JumpFixture.start()
        defer { jumpServer.stop() }
        let target = try JumpFixture.start()
        defer { target.stop() }

        let jumpCredential = try jumpServer.credential()
        let jump = try await withDeadline(30, "jump host") {
            try await SSHJumpHost.connect(host: jumpServer.host("bastion"), credential: jumpCredential, knownHostKey: nil,
                                          validateHostKey: { _, _ in true })
        }
        let credential = try target.credential()
        let profile = target.host("files")
        // The route the app takes: the task-local jump host, with options naming none.
        let sftp = try await SSHJumpHost.$current.withValue(jump) {
            try await withDeadline(30, "sftp through the jump host") {
                try await SFTPClient.connect(host: profile, credential: credential, knownHostKey: nil,
                                             validateHostKey: { _, _ in true })
            }
        }
        jump.release()

        // The target's own fixture directory is what we list: its sshd_config is there.
        let dir = try await sftp.realPath(target.dir.path)
        let names = try await sftp.list(dir).map(\.name)
        XCTAssertTrue(names.contains("sshd_config"), "\(names)")
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("clack-jump-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: config) }
        let bytes = try await sftp.download(RemotePath.join(dir, "sshd_config"), to: config, progress: nil)
        XCTAssertEqual(try Data(contentsOf: config), try Data(contentsOf: target.dir.appendingPathComponent("sshd_config")))
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertTrue(jump.isOpen, "Files holds its jump host")

        await sftp.close()
        try await withDeadline(10, "jump host closes with Files") { await jump.waitUntilClosed() }
    }
}
