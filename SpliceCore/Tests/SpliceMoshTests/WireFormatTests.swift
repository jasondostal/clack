import XCTest
@testable import SpliceMosh

final class ProtobufTests: XCTestCase {
    func testTransportInstructionRoundTrip() throws {
        let instruction = TransportInstruction(
            protocolVersion: 2, oldNum: 7, newNum: 9, ackNum: 300, throwawayNum: 5,
            diff: Data("hello".utf8), chaff: Data([1, 2, 3])
        )
        XCTAssertEqual(try TransportInstruction(decoding: instruction.encoded()), instruction)

        let shutdown = TransportInstruction(protocolVersion: 2, oldNum: 3, newNum: .max, ackNum: .max, throwawayNum: 0)
        XCTAssertEqual(try TransportInstruction(decoding: shutdown.encoded()), shutdown)
    }

    func testTransportInstructionExactBytes() {
        // Hand-encoded: field 1 varint 2, field 2 varint 0, 3 varint 1, 4 varint 150 (0x96 0x01),
        // 5 varint 0, 6 bytes "ab", 7 bytes "".
        let instruction = TransportInstruction(protocolVersion: 2, oldNum: 0, newNum: 1, ackNum: 150, throwawayNum: 0, diff: Data("ab".utf8))
        XCTAssertEqual([UInt8](instruction.encoded()),
                       [0x08, 0x02, 0x10, 0x00, 0x18, 0x01, 0x20, 0x96, 0x01, 0x28, 0x00, 0x32, 0x02, 0x61, 0x62, 0x3A, 0x00])
        // 2^64-1 is a ten-byte varint.
        let big = TransportInstruction(newNum: .max)
        let bytes = [UInt8](big.encoded())
        XCTAssertEqual(Array(bytes[4..<15]), [0x18, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
    }

    func testUnknownFieldsAreSkipped() throws {
        var w = ProtoWriter()
        w.uint(3, 42)
        w.uint(99, 7)
        w.bytes(100, Data([9, 9]))
        w.uint(4, 5)
        let decoded = try TransportInstruction(decoding: w.data)
        XCTAssertEqual(decoded.newNum, 42)
        XCTAssertEqual(decoded.ackNum, 5)
    }

    func testTruncatedMessageThrows() {
        let full = TransportInstruction(protocolVersion: 2, diff: Data("hello".utf8)).encoded()
        XCTAssertThrowsError(try TransportInstruction(decoding: full.dropLast(3)))
        XCTAssertThrowsError(try TransportInstruction(decoding: Data([0x08, 0xFF])))
    }

    func testUserMessageRoundTrip() throws {
        let instructions: [UserInstruction] = [
            .resize(width: 80, height: 24), .keystroke(Data("ls -l\r".utf8)), .resize(width: 132, height: 50),
            .keystroke(Data([0x1b, 0x4f, 0x41])),
        ]
        XCTAssertEqual(try UserMessage.decode(UserMessage.encode(instructions)), instructions)
        // Keystroke "a": instruction(1){ ext 2 { field 4 "a" } }
        XCTAssertEqual([UInt8](UserMessage.encode([.keystroke(Data("a".utf8))])), [0x0A, 0x05, 0x12, 0x03, 0x22, 0x01, 0x61])
        // Resize 80x24: instruction(1){ ext 3 { 5: 80, 6: 24 } }
        XCTAssertEqual([UInt8](UserMessage.encode([.resize(width: 80, height: 24)])), [0x0A, 0x06, 0x1A, 0x04, 0x28, 0x50, 0x30, 0x18])
    }

    func testHostMessageRoundTrip() throws {
        let instructions: [HostInstruction] = [
            .echoAck(12), .resize(width: 100, height: 30), .hostBytes(Data("\u{1b}[H\u{1b}[2Jhi".utf8)),
        ]
        XCTAssertEqual(try HostMessage.decode(HostMessage.encode(instructions)), instructions)
        XCTAssertEqual(try HostMessage.decode(Data()), [])
    }
}

final class ZlibTests: XCTestCase {
    func testRoundTripAndFormat() throws {
        let input = Data((0..<5000).map { UInt8($0 % 7) })
        let compressed = try Zlib.compress(input)
        XCTAssertLessThan(compressed.count, input.count)
        // zlib (RFC 1950) header: CM=8, and (CMF*256+FLG) % 31 == 0.
        XCTAssertEqual(compressed[0] & 0x0F, 8)
        XCTAssertEqual((Int(compressed[0]) * 256 + Int(compressed[1])) % 31, 0)
        XCTAssertEqual(try Zlib.decompress(compressed), input)
        XCTAssertEqual(try Zlib.decompress(try Zlib.compress(Data())), Data())
    }

    func testRejectsCorruptAndTruncated() throws {
        var compressed = try Zlib.compress(Data("the quick brown fox jumps over the lazy dog".utf8))
        XCTAssertThrowsError(try Zlib.decompress(compressed.dropLast(5)))
        compressed[compressed.count - 1] ^= 0xFF // Adler-32 mismatch
        XCTAssertThrowsError(try Zlib.decompress(compressed))
        XCTAssertThrowsError(try Zlib.decompress(Data([1, 2, 3, 4])))
    }

    func testDecompressLimit() throws {
        let big = try Zlib.compress(Data(count: 100_000))
        XCTAssertThrowsError(try Zlib.decompress(big, limit: 50_000)) { XCTAssertEqual($0 as? ZlibError, .tooLarge) }
    }
}

final class DatagramTests: XCTestCase {
    func testKeyParsing() {
        XCTAssertNotNil(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0w"))
        XCTAssertEqual(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0w")?.printable, "QZBB1LsUSok0qYnqUKaA0w")
        XCTAssertNil(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0"))      // 21 chars
        XCTAssertNil(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0w=="))   // padded
        XCTAssertNil(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0x"))     // non-zero padding bits
        XCTAssertNil(MoshKey(printable: "QZBB1LsUSok0qYnqUKaA0!"))
    }

    func testSealOpenLayout() throws {
        let key = MoshKey(bytes: Array(0..<16))
        let codec = try DatagramCodec(key: key)
        let packet = Packet(seq: 0x0102_0304_0506, direction: .toServer, timestamp: 0x1234, timestampReply: 0xFFFF, payload: Data("xyz".utf8))
        let wire = codec.seal(packet)
        XCTAssertEqual(wire.count, 8 + 4 + 3 + 16)
        XCTAssertEqual([UInt8](wire.prefix(8)), [0, 0, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06], "direction bit clear, seq big-endian")
        XCTAssertEqual(try codec.open(wire), packet)

        let down = Packet(seq: 5, direction: .toClient, timestamp: 1, timestampReply: 2, payload: Data())
        let downWire = codec.seal(down)
        XCTAssertEqual(downWire[0], 0x80, "direction bit set for server-to-client")
        XCTAssertEqual(try codec.open(downWire), down)

        // The nonce is authenticated: flipping the direction bit breaks the tag.
        var flipped = downWire
        flipped[0] ^= 0x80
        XCTAssertThrowsError(try codec.open(flipped)) { XCTAssertEqual($0 as? DatagramError, .authenticationFailed) }
        // A different key cannot open it.
        XCTAssertThrowsError(try DatagramCodec(key: MoshKey(bytes: Array(repeating: 7, count: 16))).open(wire))
    }

    func testTimestamp16NeverEmitsNone() {
        XCTAssertEqual(timestamp16(65535), 0)
        XCTAssertEqual(timestamp16(65536 + 10), 10)
    }
}

final class FragmentTests: XCTestCase {
    func testEncodeDecode() {
        let f = Fragment(id: 0x0A0B, index: 3, isFinal: true, contents: Data("abc".utf8))
        XCTAssertEqual([UInt8](f.encoded), [0, 0, 0, 0, 0, 0, 0x0A, 0x0B, 0x80, 0x03, 0x61, 0x62, 0x63])
        XCTAssertEqual(Fragment(decoding: f.encoded), f)
        XCTAssertNil(Fragment(decoding: Data([1, 2, 3])))
    }

    func testSplit() {
        let payload = Data((0..<25).map { UInt8($0) })
        let parts = Fragment.split(payload, id: 9, maxContents: 10)
        XCTAssertEqual(parts.map(\.contents.count), [10, 10, 5])
        XCTAssertEqual(parts.map(\.isFinal), [false, false, true])
        XCTAssertEqual(parts.map(\.index), [0, 1, 2])
        XCTAssertEqual(Fragment.split(Data(), id: 1, maxContents: 10).count, 1)
        XCTAssertEqual(Fragment.split(Data(count: 20), id: 1, maxContents: 10).map(\.isFinal), [false, true])
    }

    func testSingleFragment() {
        var assembler = FragmentAssembler()
        XCTAssertEqual(assembler.add(Fragment(id: 1, index: 0, isFinal: true, contents: Data("x".utf8))), Data("x".utf8))
    }

    func testMultiFragmentInOrder() {
        var assembler = FragmentAssembler()
        let payload = Data((0..<3000).map { UInt8($0 % 251) })
        let parts = Fragment.split(payload, id: 4, maxContents: 1000)
        XCTAssertNil(assembler.add(parts[0]))
        XCTAssertNil(assembler.add(parts[1]))
        XCTAssertEqual(assembler.add(parts[2]), payload)
    }

    func testOutOfOrderAndDuplicates() {
        var assembler = FragmentAssembler()
        let payload = Data((0..<4500).map { UInt8($0 % 13) })
        let parts = Fragment.split(payload, id: 77, maxContents: 1000)
        XCTAssertEqual(parts.count, 5)
        XCTAssertNil(assembler.add(parts[4])) // final first: total known, pieces missing
        XCTAssertNil(assembler.add(parts[2]))
        XCTAssertNil(assembler.add(parts[2])) // duplicate
        XCTAssertNil(assembler.add(parts[0]))
        XCTAssertNil(assembler.add(parts[3]))
        XCTAssertNil(assembler.add(parts[0])) // duplicate
        XCTAssertEqual(assembler.add(parts[1]), payload)
        // Late duplicates of a completed instruction do not produce it again.
        XCTAssertNil(assembler.add(parts[1]))
        XCTAssertNil(assembler.add(parts[4]))
        XCTAssertEqual(assembler.pendingCount, 0)
    }

    func testInterleavedInstructionsAndStaleIDs() {
        var assembler = FragmentAssembler()
        let a = Fragment.split(Data(repeating: 1, count: 20), id: 10, maxContents: 10)
        let b = Fragment.split(Data(repeating: 2, count: 20), id: 11, maxContents: 10)
        XCTAssertNil(assembler.add(a[0]))
        XCTAssertNil(assembler.add(b[1]))
        XCTAssertEqual(assembler.add(b[0]), Data(repeating: 2, count: 20)) // completes b
        // a is older than the completed b: stale, dropped.
        XCTAssertNil(assembler.add(a[1]))
        XCTAssertEqual(assembler.pendingCount, 0)
        let c = Fragment.split(Data(repeating: 3, count: 20), id: 12, maxContents: 10)
        XCTAssertNil(assembler.add(c[1]))
        XCTAssertEqual(assembler.add(c[0]), Data(repeating: 3, count: 20))
    }

    func testPartialsAreBounded() {
        var assembler = FragmentAssembler()
        for id in 1...20 {
            _ = assembler.add(Fragment(id: UInt64(id), index: 0, isFinal: false, contents: Data([1])))
        }
        XCTAssertLessThanOrEqual(assembler.pendingCount, assembler.maxPartials)
    }
}

final class BootstrapTests: XCTestCase {
    func testParsesPTYOutput() {
        let output = "\r\r\n\r\nMOSH CONNECT 60001 QZBB1LsUSok0qYnqUKaA0w\r\n\r\nmosh-server (mosh 1.4.0) [build mosh 1.4.0]\r\nCopyright 2012 Keith Winstein <mosh-devel@mit.edu>\r\n\r\n[mosh-server detached, pid = 512797]\r\n"
        XCTAssertEqual(MoshBootstrap.parse(output), MoshConnectInfo(port: 60001, key: "QZBB1LsUSok0qYnqUKaA0w", serverPID: 512797))
    }

    func testParsesPlainOutputWithoutPID() {
        XCTAssertEqual(MoshBootstrap.parse("MOSH CONNECT 60999 AAAAAAAAAAAAAAAAAAAAAA\n"),
                       MoshConnectInfo(port: 60999, key: "AAAAAAAAAAAAAAAAAAAAAA", serverPID: nil))
    }

    func testIgnoresNoiseAndRejectsBadLines() {
        XCTAssertNil(MoshBootstrap.parse(""))
        XCTAssertNil(MoshBootstrap.parse("mosh-server: command not found\r\n"))
        XCTAssertNil(MoshBootstrap.parse("MOSH CONNECT 0 QZBB1LsUSok0qYnqUKaA0w\n"))
        XCTAssertNil(MoshBootstrap.parse("MOSH CONNECT 70000 QZBB1LsUSok0qYnqUKaA0w\n"))
        XCTAssertNil(MoshBootstrap.parse("MOSH CONNECT 60001 tooshort\n"))
        XCTAssertNil(MoshBootstrap.parse("MOSH CONNECT 60001 QZBB1LsUSok0qYnqUKaA0w extra\n"))
        XCTAssertNil(MoshBootstrap.parse("echo MOSH CONNECT 60001 QZBB1LsUSok0qYnqUKaA0w\n"))
        // A login banner before the real line is fine.
        XCTAssertEqual(MoshBootstrap.parse("Welcome!\nlast login...\r\nMOSH CONNECT 60002 QZBB1LsUSok0qYnqUKaA0w\r\n")?.port, 60002)
    }

    func testCommandLine() {
        var options = MoshServerOptions.default
        options.networkTimeoutSeconds = 60
        XCTAssertEqual(MoshBootstrap.command(options: options, startupCommand: nil),
                       "MOSH_SERVER_NETWORK_TMOUT=60 mosh-server new -s -c 256 -l LANG=C.UTF-8")
        XCTAssertEqual(MoshBootstrap.command(options: options, startupCommand: "echo 'hi'; read x"),
                       "MOSH_SERVER_NETWORK_TMOUT=60 mosh-server new -s -c 256 -l LANG=C.UTF-8 -- /bin/sh -c 'echo '\\''hi'\\''; read x'")
    }
}
