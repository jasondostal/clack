import Foundation
import XCTest
@testable import ClackSFTP

/// Packet encode/decode against byte strings written out by hand from
/// draft-ietf-secsh-filexfer-02.
final class SFTPWireTests: XCTestCase {
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func bytes(_ hex: String) -> Data {
        let clean = hex.replacingOccurrences(of: " ", with: "")
        var out = Data()
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            out.append(UInt8(clean[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    func testInitIsLengthTypeVersion() {
        XCTAssertEqual(hex(SFTPRequest.initialize(version: 3).encode(id: 99)), "00000005" + "01" + "00000003")
    }

    func testOpenEncodesIdPathFlagsAndEmptyAttributes() {
        let packet = SFTPRequest.open(path: "/a b", flags: [.write, .create, .truncate], attributes: SFTPAttributes()).encode(id: 7)
        // len=1+4+4+4+4+4 = 21 ("/a b" is 4 bytes)
        XCTAssertEqual(hex(packet), "00000015" + "03" + "00000007" + "00000004" + "2f612062" + "0000001a" + "00000000")
    }

    func testReadEncodesHandleOffset64AndLength() {
        let packet = SFTPRequest.read(handle: Data([0xAA, 0xBB]), offset: 0x1_0000_0002, length: 32768).encode(id: 1)
        XCTAssertEqual(hex(packet), "00000017" + "05" + "00000001" + "00000002aabb" + "0000000100000002" + "00008000")
    }

    func testWriteCarriesDataAsAString() {
        let packet = SFTPRequest.write(handle: Data("h".utf8), offset: 3, data: Data([1, 2, 3])).encode(id: 2)
        XCTAssertEqual(hex(packet), "00000019" + "06" + "00000002" + "0000000168" + "0000000000000003" + "00000003010203")
    }

    func testPosixRenameIsAnExtendedRequest() {
        let packet = SFTPRequest.posixRename(from: "a", to: "b").encode(id: 5)
        let name = Data("posix-rename@openssh.com".utf8)
        XCTAssertEqual(hex(packet), String(format: "%08x", 1 + 4 + 4 + name.count + 5 + 5) + "c8" + "00000005"
                       + String(format: "%08x", name.count) + hex(name) + "0000000161" + "0000000162")
    }

    func testSetstatPermissionsOnly() {
        let packet = SFTPRequest.setstat(path: "f", attributes: SFTPAttributes(permissions: 0o600)).encode(id: 4)
        XCTAssertEqual(hex(packet), "00000012" + "09" + "00000004" + "0000000166" + "00000004" + "00000180")
    }

    func testAttributesRoundTripEveryField() throws {
        let attrs = SFTPAttributes(size: 1 << 40 | 5, uid: 1000, gid: 100, permissions: 0o100644,
                                   accessTime: 1_600_000_000, modifyTime: 1_700_000_000,
                                   extended: [("a@x", "1"), ("b@y", "")])
        var w = SFTPWriter()
        w.attributes(attrs)
        XCTAssertEqual(hex(Data(w.bytes.prefix(4))), "8000000f")
        var r = SFTPReader(Data(w.bytes))
        XCTAssertEqual(try r.attributes(), attrs)
        XCTAssertTrue(r.isAtEnd)
    }

    func testAttributesWithOnlySomeFlags() throws {
        // flags = SIZE | PERMISSIONS: size, then permissions; no uid/gid or times.
        var r = SFTPReader(bytes("00000005 0000000000000010 000041ed"))
        let attrs = try r.attributes()
        XCTAssertEqual(attrs.size, 16)
        XCTAssertEqual(attrs.permissions, 0o40755)
        XCTAssertNil(attrs.uid)
        XCTAssertNil(attrs.modifyTime)
        XCTAssertEqual(attrs.kind, .directory)
    }

    func testFileKindFromModeBits() {
        XCTAssertEqual(RemoteFileKind(mode: 0o100644), .file)
        XCTAssertEqual(RemoteFileKind(mode: 0o040755), .directory)
        XCTAssertEqual(RemoteFileKind(mode: 0o120777), .symlink)
        XCTAssertEqual(RemoteFileKind(mode: 0o020666), .other)
    }

    func testDecodeVersionWithExtensions() throws {
        let body = bytes("02 00000003" + "00000018" + hex(Data("posix-rename@openssh.com".utf8)) + "0000000131")
        guard case .version(let version, let extensions) = try SFTPResponse.decode(body) else { return XCTFail() }
        XCTAssertEqual(version, 3)
        XCTAssertEqual(extensions["posix-rename@openssh.com"], Data("1".utf8))
    }

    func testDecodeStatusWithAndWithoutMessage() throws {
        let full = bytes("65 0000002a 00000002 0000000c" + hex(Data("No such file".utf8)) + "00000002656e")
        XCTAssertEqual(try SFTPResponse.decode(full), .status(id: 42, code: 2, message: "No such file"))
        // Pre-v3 servers stop after the code.
        XCTAssertEqual(try SFTPResponse.decode(bytes("65 00000001 00000000")), .status(id: 1, code: 0, message: ""))
    }

    func testDecodeHandleDataAndAttrs() throws {
        XCTAssertEqual(try SFTPResponse.decode(bytes("66 00000003 00000002 0102")), .handle(id: 3, Data([1, 2])))
        XCTAssertEqual(try SFTPResponse.decode(bytes("67 00000004 00000003 414243")), .data(id: 4, Data("ABC".utf8)))
        XCTAssertEqual(try SFTPResponse.decode(bytes("69 00000005 00000001 0000000000000009")),
                       .attrs(id: 5, SFTPAttributes(size: 9)))
    }

    func testDecodeNameWithUnicodeFilename() throws {
        let name = Data("naïve ü 日本.txt".utf8)
        let body = bytes("68 00000009 00000001" + String(format: "%08x", name.count) + hex(name) + "00000001" + "2d" + "00000000")
        guard case .name(let id, let names) = try SFTPResponse.decode(body) else { return XCTFail() }
        XCTAssertEqual(id, 9)
        XCTAssertEqual(names, [SFTPName(filename: "naïve ü 日本.txt", longname: "-", attributes: SFTPAttributes())])
    }

    func testTruncatedPacketsAreProtocolViolations() {
        XCTAssertThrowsError(try SFTPResponse.decode(bytes("67 00000004 00000010 4142"))) { error in
            guard case SFTPError.protocolViolation = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try SFTPResponse.decode(bytes("fe 00000001")))
        XCTAssertThrowsError(try SFTPResponse.decode(Data()))
    }

    func testResponseEncodersRoundTrip() throws {
        let samples: [SFTPResponse] = [
            .version(3, extensions: ["a": Data("1".utf8)]),
            .status(id: 1, code: 4, message: "Failure"),
            .handle(id: 2, Data("h1".utf8)),
            .data(id: 3, Data(repeating: 7, count: 1000)),
            .name(id: 4, [SFTPName(filename: "x", longname: "y", attributes: SFTPAttributes(size: 3, permissions: 0o100600))]),
            .attrs(id: 5, SFTPAttributes(uid: 1, gid: 2)),
        ]
        for sample in samples {
            var framer = SFTPFramer()
            framer.append(sample.encode())
            let body = try XCTUnwrap(try framer.next())
            XCTAssertEqual(try SFTPResponse.decode(body), sample)
        }
    }

    func testFramerHandlesSplitsAndSeveralPacketsPerChunk() throws {
        let a = SFTPResponse.status(id: 1, code: 0, message: "").encode()
        let b = SFTPResponse.data(id: 2, Data(repeating: 1, count: 70_000)).encode()
        let c = SFTPResponse.handle(id: 3, Data("z".utf8)).encode()
        let stream = a + b + c
        var framer = SFTPFramer()
        var bodies: [Data] = []
        var index = 0
        // Odd chunk sizes: a packet split across chunks, and chunks with several packets.
        for size in [3, 1, 20, 9000, 61_000, 100_000] where index < stream.count {
            let end = min(stream.count, index + size)
            framer.append(stream.subdata(in: index..<end))
            index = end
            while let body = try framer.next() { bodies.append(body) }
        }
        XCTAssertEqual(index, stream.count)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(try SFTPResponse.decode(bodies[1]), .data(id: 2, Data(repeating: 1, count: 70_000)))
        XCTAssertEqual(framer.pending, 0)
    }

    func testFramerRejectsAbsurdLengths() {
        var framer = SFTPFramer()
        framer.append(bytes("7fffffff 65"))
        XCTAssertThrowsError(try framer.next())
        var zero = SFTPFramer()
        zero.append(bytes("00000000"))
        XCTAssertThrowsError(try zero.next())
    }

    // MARK: Errors

    func testStatusCodesMapToTypedErrors() {
        XCTAssertEqual(SFTPError.fromStatus(code: 2, message: "No such file", path: "/x"), .noSuchFile(path: "/x", message: "No such file"))
        XCTAssertEqual(SFTPError.fromStatus(code: 3, message: "", path: "/y"), .permissionDenied(path: "/y", message: "Permission denied"))
        XCTAssertEqual(SFTPError.fromStatus(code: 4, message: "Failure", path: nil), .failure(path: nil, message: "Failure"))
        XCTAssertEqual(SFTPError.fromStatus(code: 8, message: "nope", path: nil), .unsupported("nope"))
        XCTAssertEqual(SFTPError.fromStatus(code: 7, message: "", path: nil), .connectionLost("Connection lost"))
        XCTAssertEqual(SFTPError.fromStatus(code: 5, message: "bad", path: nil), .server(code: 5, message: "bad"))
        XCTAssertEqual(SFTPError.fromStatus(code: 77, message: "", path: nil), .server(code: 77, message: "Error 77"))
    }

    func testErrorDescriptionsNameThePath() {
        XCTAssertEqual(SFTPError.noSuchFile(path: "/tmp/a", message: "No such file").description, "No such file: /tmp/a")
        XCTAssertEqual(SFTPError.permissionDenied(path: nil, message: "Permission denied").localizedDescription, "Permission denied")
    }

    // MARK: Paths

    func testRemotePathArithmetic() {
        XCTAssertEqual(RemotePath.join("/home/me", "a b"), "/home/me/a b")
        XCTAssertEqual(RemotePath.join("/", "etc"), "/etc")
        XCTAssertEqual(RemotePath.parent(of: "/home/me/x"), "/home/me")
        XCTAssertEqual(RemotePath.parent(of: "/home"), "/")
        XCTAssertEqual(RemotePath.parent(of: "/"), "/")
        XCTAssertEqual(RemotePath.parent(of: "/home/me/"), "/home")
        XCTAssertEqual(RemotePath.name(of: "/home/me/日本"), "日本")
        XCTAssertEqual(RemotePath.name(of: "/"), "/")
        let crumbs = RemotePath.breadcrumbs("/home/me")
        XCTAssertEqual(crumbs.map(\.name), ["/", "home", "me"])
        XCTAssertEqual(crumbs.map(\.path), ["/", "/home", "/home/me"])
        XCTAssertTrue(RemotePath.isValidName("new folder"))
        XCTAssertFalse(RemotePath.isValidName("a/b"))
        XCTAssertFalse(RemotePath.isValidName(".."))
        XCTAssertFalse(RemotePath.isValidName(""))
    }

    func testPermissionStringAndProgressFraction() {
        let entry = RemoteFileEntry(name: "x", path: "/x", kind: .file, permissions: 0o754)
        XCTAssertEqual(entry.permissionString, "rwxr-xr--")
        XCTAssertEqual(TransferProgress(completed: 5, total: 10).fraction, 0.5)
        XCTAssertEqual(TransferProgress(completed: 0, total: 0).fraction, 1)
        XCTAssertNil(TransferProgress(completed: 5, total: nil).fraction)
    }
}
