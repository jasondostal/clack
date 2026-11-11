import XCTest
@testable import SpliceMosh

/// The protocol engine against a scripted server, with a fake clock. No network.
final class SessionEngineTests: XCTestCase {
    private let key = MoshKey(bytes: (0..<16).map { UInt8($0 * 3) })

    /// Plays the server side of the wire format.
    private final class FakeServer {
        let codec: DatagramCodec
        var seq: UInt64 = 0
        var fragmentID: UInt64 = 0
        var assembler = FragmentAssembler()

        init(key: MoshKey) throws { codec = try DatagramCodec(key: key) }

        func datagrams(old: UInt64, new: UInt64, ack: UInt64, host: [HostInstruction], maxContents: Int = 1000,
                       timestampReply: UInt16 = 0xFFFF) throws -> [Data] {
            let diff = host.isEmpty ? Data() : HostMessage.encode(host)
            let instruction = TransportInstruction(protocolVersion: 2, oldNum: old, newNum: new, ackNum: ack, throwawayNum: old, diff: diff)
            fragmentID += 1
            return Fragment.split(try Zlib.compress(instruction.encoded()), id: fragmentID, maxContents: maxContents).map {
                seq += 1
                return codec.seal(Packet(seq: seq, direction: .toClient, timestamp: 100, timestampReply: timestampReply, payload: $0.encoded))
            }
        }

        /// Decodes what the client sent.
        func read(_ datagrams: [Data]) throws -> [(packet: Packet, instruction: TransportInstruction)] {
            var out: [(Packet, TransportInstruction)] = []
            for d in datagrams {
                let packet = try codec.open(d)
                guard let fragment = Fragment(decoding: packet.payload), let whole = assembler.add(fragment) else { continue }
                out.append((packet, try TransportInstruction(decoding: Zlib.decompress(whole))))
            }
            return out
        }
    }

    func testFirstSendIsResizeAndSequenceIncreases() throws {
        let session = try MoshSession(key: key, now: 1000)
        let server = try FakeServer(key: key)
        session.queueResize(cols: 80, rows: 24)
        let sent = try server.read(session.tick(now: 1001))
        XCTAssertEqual(sent.count, 1)
        let (packet, instruction) = sent[0]
        XCTAssertEqual(packet.direction, .toServer)
        XCTAssertEqual(packet.seq, 0)
        XCTAssertEqual(instruction.protocolVersion, 2)
        XCTAssertEqual(instruction.oldNum, 0)
        XCTAssertEqual(instruction.newNum, 1)
        XCTAssertEqual(try UserMessage.decode(instruction.diff), [.resize(width: 80, height: 24)])

        session.queueKeystrokes(Data("ab".utf8))
        // Before any RTT sample SRTT is 1000 ms, so frames are 500 ms apart.
        XCTAssertTrue(session.tick(now: 1100).isEmpty)
        let next = try server.read(session.tick(now: 1501))
        XCTAssertEqual(next.first?.packet.seq, 1)
        // Unacked but recent: diff is relative to state 1 (assumed received).
        XCTAssertEqual(next.first?.instruction.oldNum, 1)
        XCTAssertEqual(next.first?.instruction.newNum, 2)
        XCTAssertEqual(try UserMessage.decode(next.first!.instruction.diff), [.keystroke(Data("ab".utf8))])
    }

    func testAppliesOnlyDiffsFromCurrentStateAndAcksThem() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        session.queueResize(cols: 80, rows: 24)
        _ = session.tick(now: 1)

        // 0 -> 1 applies.
        var out = session.receive(try server.datagrams(old: 0, new: 1, ack: 1, host: [.hostBytes(Data("A".utf8))])[0], now: 10)
        XCTAssertEqual(out.host, [.hostBytes(Data("A".utf8))])
        XCTAssertEqual(session.remoteNum, 1)
        // Duplicate of 1: ignored.
        out = session.receive(try server.datagrams(old: 0, new: 1, ack: 1, host: [.hostBytes(Data("A".utf8))])[0], now: 11)
        XCTAssertEqual(out.host, [])
        // 2 -> 3 while we hold 1: cannot apply.
        out = session.receive(try server.datagrams(old: 2, new: 3, ack: 1, host: [.hostBytes(Data("C".utf8))])[0], now: 12)
        XCTAssertEqual(out.host, [])
        XCTAssertEqual(session.remoteNum, 1)
        XCTAssertEqual(session.stats.diffsSkippedOldState, 1)
        // 1 -> 3 applies.
        out = session.receive(try server.datagrams(old: 1, new: 3, ack: 1, host: [.hostBytes(Data("BC".utf8))])[0], now: 13)
        XCTAssertEqual(out.host, [.hostBytes(Data("BC".utf8))])

        // The ack for the newly applied state goes out at once, acking 3.
        XCTAssertEqual(session.waitTime(now: 13), 0)
        let acks = try server.read(session.tick(now: 13))
        XCTAssertEqual(acks.last?.instruction.ackNum, 3)
    }

    func testMultiFragmentHostDiff() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        let big = Data((0..<20_000).map { _ in UInt8.random(in: 0x20...0x7E) })
        let datagrams = try server.datagrams(old: 0, new: 1, ack: 0, host: [.hostBytes(big)], maxContents: 1200)
        XCTAssertGreaterThan(datagrams.count, 3)
        var applied: [HostInstruction] = []
        for d in datagrams.reversed() { applied += session.receive(d, now: 5).host }
        XCTAssertEqual(applied, [.hostBytes(big)])
    }

    func testRejectsForgedAndReflectedDatagrams() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        var forged = try server.datagrams(old: 0, new: 1, ack: 0, host: [.hostBytes(Data("x".utf8))])[0]
        forged[forged.count - 1] ^= 1
        XCTAssertEqual(session.receive(forged, now: 1).host, [])
        XCTAssertEqual(session.stats.rejectedDatagrams, 1)

        // Our own outgoing datagram played back at us.
        session.queueKeystrokes(Data("q".utf8))
        let mine = session.tick(now: 2)
        XCTAssertEqual(session.receive(mine[0], now: 3).host, [])
        XCTAssertEqual(session.stats.wrongDirection, 1)
    }

    func testHeartbeatEveryAckInterval() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        session.queueResize(cols: 80, rows: 24)
        _ = session.tick(now: 0)
        _ = session.receive(try server.datagrams(old: 0, new: 1, ack: 1, host: [])[0], now: 50)
        var heartbeats: [TransportInstruction] = []
        var now: UInt64 = 100
        while now < 10_000 {
            heartbeats += try server.read(session.tick(now: now)).map(\.instruction)
            now += 50
        }
        // Empty instructions with fresh state numbers, about every 3 s.
        XCTAssertGreaterThanOrEqual(heartbeats.count, 3)
        XCTAssertTrue(heartbeats.allSatisfy { $0.diff.isEmpty || (try? UserMessage.decode($0.diff)) == [] })
        let nums = heartbeats.map(\.newNum)
        XCTAssertEqual(nums, nums.sorted())
        XCTAssertEqual(Set(nums).count, nums.count)
    }

    func testRemoteShutdownIsAckedOnce() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        _ = session.receive(try server.datagrams(old: 0, new: 1, ack: 0, host: [.hostBytes(Data("x".utf8))])[0], now: 1)
        let out = session.receive(try server.datagrams(old: 1, new: .max, ack: 0, host: [])[0], now: 2)
        XCTAssertTrue(out.remoteShutdown)
        XCTAssertFalse(session.ackedServerShutdown)
        var sent: [TransportInstruction] = []
        var now: UInt64 = 2
        while !session.ackedServerShutdown && now < 2000 {
            sent += try server.read(session.tick(now: now)).map(\.instruction)
            now += 10
        }
        XCTAssertTrue(session.ackedServerShutdown)
        XCTAssertEqual(sent.last?.ackNum, .max)
    }

    func testLocalShutdownRetriesUntilAcked() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        session.queueResize(cols: 80, rows: 24)
        _ = session.tick(now: 0)
        _ = session.receive(try server.datagrams(old: 0, new: 1, ack: 1, host: [])[0], now: 20)
        session.startShutdown(now: 30)
        var shutdowns = 0
        var now: UInt64 = 30
        while now < 600 {
            shutdowns += try server.read(session.tick(now: now)).filter { $0.instruction.newNum == .max }.count
            now += 10
        }
        XCTAssertGreaterThanOrEqual(shutdowns, 2, "keeps resending until acked")
        XCTAssertFalse(session.shutdownAcknowledged)
        _ = session.receive(try server.datagrams(old: 1, new: 2, ack: .max, host: [])[0], now: now)
        XCTAssertTrue(session.shutdownAcknowledged)
    }

    func testRTTEstimateFromTimestampReply() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        session.queueKeystrokes(Data("x".utf8))
        _ = session.tick(now: 10_000)
        // Reply carries our timestamp from 40 ms ago.
        _ = session.receive(try server.datagrams(old: 0, new: 1, ack: 1, host: [], timestampReply: timestamp16(10_000))[0], now: 10_040)
        XCTAssertEqual(session.srtt, 40, accuracy: 0.001)
        XCTAssertEqual(session.sendInterval, 20)
    }

    func testSequenceNumbersSurviveAcrossManySends() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        var seqs: [UInt64] = []
        for i in 0..<20 {
            session.queueKeystrokes(Data([UInt8(65 + i)]))
            seqs += try server.read(session.tick(now: UInt64(i) * 300)).map(\.packet.seq)
        }
        XCTAssertEqual(seqs, Array(0..<UInt64(seqs.count)))
    }

    func testLargePasteFragments() throws {
        let session = try MoshSession(key: key, now: 0)
        let server = try FakeServer(key: key)
        // Incompressible, so it really needs several datagrams.
        let paste = Data((0..<6000).map { _ in UInt8.random(in: 0...255) })
        session.queueKeystrokes(paste)
        let datagrams = session.tick(now: 1)
        XCTAssertGreaterThan(datagrams.count, 1)
        XCTAssertTrue(datagrams.allSatisfy { $0.count <= MoshSession.datagramBudget })
        let decoded = try server.read(datagrams)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(try UserMessage.decode(decoded[0].instruction.diff), [.keystroke(paste)])
    }
}
