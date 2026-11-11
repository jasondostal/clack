import Foundation
import SwiftTerm
@testable import ClackMosh

/// The server side of the mosh protocol, in-process and clock-driven, for offline tests.
/// It follows the sender and receiver rules listed in MoshSession.swift's header from the
/// server's point of view, and the echo-ack rule from Prediction.swift's. Its "screen" is
/// the byte log the fake program printed, so a diff from any state is just the log
/// suffix since that state (plus echo ack and resize), which is exactly applicable to
/// that state's screen.
///
/// For resumed sessions it also behaves like mosh-server in these respects (see
/// Resume.swift for the facts): it keeps sent states the way mosh does (the acked one and
/// those right after it survive a silence), stops sending 40 s after it last heard from the
/// client and follows the client to a new address only on an in-sequence datagram, exits
/// after `networkTimeout` without a new user state, and records the two things a resumed
/// client must never do: send a user state that does not extend the one it processed last
/// (mosh-server asserts), or reuse a state number with other content (it would be ignored).
final class FakeMoshServer {
    struct Stats {
        var diffsSent = 0
        var prospectiveResends = 0
        var heartbeats = 0
        var userStatesApplied = 0
        var userDiffsSkipped = 0
    }

    let codec: DatagramCodec
    let app: FakeShell
    private(set) var stats = Stats()
    /// While true the server neither sends nor reads (like SIGSTOP).
    var paused = false
    /// The process has exited (killed, or its network timeout): nothing in, nothing out.
    private(set) var exited = false
    /// MOSH_SERVER_NETWORK_TMOUT, in ms.
    var networkTimeout: UInt64?
    /// Where replies go: the source of the newest in-sequence datagram.
    private(set) var clientAddress = 0
    private var lastHeard: UInt64
    private var lastNewUserState: UInt64
    /// mosh-server would have aborted (assert) on a user state that does not extend the last.
    private(set) var prefixViolations = 0
    /// A state number it already held arrived again with other content (it is ignored).
    private(set) var numberReuses = 0
    static let detachAfter: UInt64 = 40_000

    func kill() { exited = true }

    /// SIGTERM: mosh-server tells the client the session is over (its shutdown state) and
    /// exits once that is acknowledged; with no client address it exits at once.
    func terminate(now: UInt64) {
        if now > lastHeard + Self.detachAfter { exited = true } else { shuttingDown = true }
    }
    private var shuttingDown = false

    // Datagram layer
    private var seq: UInt64 = 0
    private var expectedSeq: UInt64 = 0
    private var heldTimestamp: UInt16?
    private var heldAt: UInt64 = 0
    private(set) var srtt: Double = 1000
    private var rttvar: Double = 500
    private var haveSample = false
    private var assembler = FragmentAssembler()
    private var fragmentID: UInt64 = 0

    // User stream (received)
    private var userStates: [UInt64: Int] = [0: 0]
    private(set) var userNum: UInt64 = 0
    /// The events of the newest state processed (every held state is a prefix of it).
    private var processed: [UserInstruction] = []
    private var inputHistory: [(num: UInt64, at: UInt64)] = []
    private var ackOwedSince: UInt64?
    private(set) var clientShutdown = false

    // Host stream (sent)
    private struct HostState {
        var num: UInt64
        var logLength: Int
        var echoAck: UInt64
        var size: (Int, Int)
        var timestamp: UInt64
    }
    private(set) var log = Data()
    private var resizes: [(offset: Int, cols: Int, rows: Int)] = []
    private var echoAck: UInt64 = 0
    private var size: (Int, Int)
    private var sent: [HostState]
    private var lastSendTime: UInt64 = 0
    private var changedAt: UInt64?
    private var nextHeartbeat: UInt64 = 0

    init(key: MoshKey, cols: Int = 80, rows: Int = 24, now: UInt64) throws {
        codec = try DatagramCodec(key: key)
        size = (cols, rows)
        app = FakeShell(cols: cols, rows: rows)
        sent = [HostState(num: 0, logLength: 0, echoAck: 0, size: (cols, rows), timestamp: now)]
        nextHeartbeat = now + 3000
        lastHeard = now
        lastNewUserState = now
        appendOutput(app.start(), now: now)
    }

    // MARK: Receive

    func receive(_ datagram: Data, now: UInt64, from address: Int = 0) {
        guard !paused, !exited, let packet = try? codec.open(datagram), packet.direction == .toServer else { return }
        if packet.seq >= expectedSeq {
            expectedSeq = packet.seq + 1
            clientAddress = address
            lastHeard = now
            if packet.timestamp != Packet.noTimestamp {
                heldTimestamp = packet.timestamp
                heldAt = now
            }
            if packet.timestampReply != Packet.noTimestamp {
                let sample = Double(UInt16(truncatingIfNeeded: Int(timestamp16(now)) - Int(packet.timestampReply)))
                if sample < 5000 {
                    if !haveSample { srtt = sample; rttvar = sample / 2; haveSample = true }
                    else { rttvar = 0.75 * rttvar + 0.25 * abs(srtt - sample); srtt = 0.875 * srtt + 0.125 * sample }
                }
            }
        }
        guard let fragment = Fragment(decoding: packet.payload), let whole = assembler.add(fragment),
              let raw = try? Zlib.decompress(whole), let instruction = try? TransportInstruction(decoding: raw)
        else { return }

        // Their ack of our host states.
        if let index = sent.firstIndex(where: { $0.num == instruction.ackNum }) {
            sent.removeFirst(index)
        }
        if shuttingDown && instruction.ackNum == MoshSession.shutdownNum {
            exited = true
            return
        }
        // Expand coalesced keystrokes into single events to count like the client does.
        var flat: [UserInstruction] = []
        if let events = try? UserMessage.decode(instruction.diff) {
            for event in events {
                if case .keystroke(let keys) = event { for b in keys { flat.append(.keystroke(Data([b]))) } } else { flat.append(event) }
            }
        }
        let content = userStates[instruction.oldNum].map { Array(processed.prefix($0)) + flat }
        if let known = userStates[instruction.newNum] {
            // Already held: ignored, whatever it carries.
            if let content, content != Array(processed.prefix(known)) { numberReuses += 1 }
            if instruction.newNum == userNum { ackOwedSince = ackOwedSince ?? now }
            return
        }
        guard instruction.newNum > userNum, let content else {
            stats.userDiffsSkipped += 1
            return
        }
        guard content.count >= processed.count, Array(content.prefix(processed.count)) == processed else {
            // mosh-server's UserStream::diff_from asserts here.
            prefixViolations += 1
            exited = true
            return
        }
        let fresh = Array(content[processed.count...])
        processed = content
        lastNewUserState = now
        userStates[instruction.newNum] = content.count
        userStates = userStates.filter { $0.key >= instruction.throwawayNum }
        userNum = instruction.newNum
        stats.userStatesApplied += 1
        ackOwedSince = ackOwedSince ?? now
        if instruction.newNum == MoshSession.shutdownNum { clientShutdown = true }
        var keys = Data()
        for event in fresh {
            switch event {
            case .keystroke(let k): keys.append(k)
            case .resize(let w, let h):
                if !keys.isEmpty { appendOutput(app.input(keys, now: now), now: now); keys = Data() }
                size = (Int(w), Int(h))
                resizes.append((log.count, Int(w), Int(h)))
                appendOutput(app.resize(cols: Int(w), rows: Int(h)), now: now)
            }
        }
        if !keys.isEmpty { appendOutput(app.input(keys, now: now), now: now) }
        if !fresh.isEmpty { inputHistory.append((instruction.newNum, now)) }
    }

    private func appendOutput(_ bytes: Data, now: UInt64) {
        guard !bytes.isEmpty else { return }
        log.append(bytes)
        changedAt = changedAt ?? now
    }

    // MARK: Send

    private var rto: UInt64 { min(max(UInt64((srtt + 4 * rttvar).rounded(.up)), 50), 1000) }
    private var sendInterval: UInt64 { min(max(UInt64((srtt / 2).rounded(.up)), 20), 250) }

    private var currentChanged: Bool {
        let last = sent[sent.count - 1]
        return last.logLength != log.count || last.echoAck != echoAck || last.size != size
    }

    func tick(now: UInt64) -> [Data] {
        guard !paused, !exited else { return [] }
        if let timeout = networkTimeout, now >= lastNewUserState + timeout {
            exited = true
            return []
        }
        // Detached: nothing is sent until the client is heard again.
        guard now <= lastHeard + Self.detachAfter else { return [] }
        if shuttingDown {
            guard now >= lastSendTime + sendInterval else { return [] }
            return sendInstruction(old: assumedState(now: now).num, new: MoshSession.shutdownNum, diff: Data(), now: now)
        }
        appendOutput(app.tick(now: now), now: now)
        // Echo ack: newest input state received at least 50 ms ago.
        if let newest = inputHistory.last(where: { $0.at + 50 <= now }), newest.num > echoAck {
            echoAck = newest.num
            changedAt = changedAt ?? now
            inputHistory.removeAll { $0.num < newest.num }
        }
        if clientShutdown {
            // Ack the shutdown request (each time it arrives), then nothing else.
            if ackOwedSince != nil { return sendEmpty(now: now) }
            return []
        }

        let assumed = assumedState(now: now)
        let wantsFrame = !Self.same(stateContents(), assumed)
        if wantsFrame {
            // New output waits 8 ms to coalesce; a retransmission only for the interval.
            let due = max(lastSendTime + sendInterval, (changedAt ?? 0) + 8)
            guard now >= due else { return [] }
            return sendFrame(now: now, assumed: assumed)
        }
        if let owed = ackOwedSince, now >= owed + 100 { return sendEmpty(now: now) }
        if now >= nextHeartbeat { stats.heartbeats += 1; return sendEmpty(now: now) }
        return []
    }

    func nextWake(now: UInt64) -> UInt64 {
        if exited { return .max }
        let timeoutAt = networkTimeout.map { lastNewUserState + $0 } ?? .max
        if now > lastHeard + Self.detachAfter { return max(timeoutAt, now + 1) }
        var next = min(nextHeartbeat, lastHeard + Self.detachAfter + 1, timeoutAt)
        if let owed = ackOwedSince { next = min(next, owed + 100) }
        if let at = inputHistory.first(where: { $0.num > echoAck })?.at { next = min(next, at + 50) }
        if !Self.same(stateContents(), assumedState(now: now)) {
            next = min(next, max(lastSendTime + sendInterval, (changedAt ?? 0) + 8))
            // The assumed state may fall back to the acked one later.
        }
        if sent.count > 1 { next = min(next, sent[sent.count - 1].timestamp + rto + 100 + 1) }
        if let appWake = app.nextWake(now: now) { next = min(next, appWake) }
        return max(next, now + 1)
    }

    private func stateContents() -> HostState {
        HostState(num: 0, logLength: log.count, echoAck: echoAck, size: size, timestamp: 0)
    }

    private static func same(_ a: HostState, _ b: HostState) -> Bool {
        a.logLength == b.logLength && a.echoAck == b.echoAck && a.size == b.size
    }

    private func assumedState(now: UInt64) -> HostState {
        var assumed = sent[0]
        for state in sent.dropFirst() {
            if now - state.timestamp < rto + 100 { assumed = state } else { break }
        }
        return assumed
    }

    private func diff(from old: HostState) -> [HostInstruction] {
        var out: [HostInstruction] = []
        if old.echoAck != echoAck { out.append(.echoAck(echoAck)) }
        if old.size != size { out.append(.resize(width: Int32(size.0), height: Int32(size.1))) }
        if old.logLength != log.count { out.append(.hostBytes(log.subdata(in: old.logLength..<log.count))) }
        return out
    }

    private func sendFrame(now: UInt64, assumed: HostState) -> [Data] {
        var base = assumed
        var instructions = diff(from: assumed)
        if assumed.num != sent[0].num {
            let resend = diff(from: sent[0])
            let proposed = HostMessage.encode(instructions).count, alternative = HostMessage.encode(resend).count
            if alternative <= proposed || (alternative < 1000 && alternative - proposed < 100) {
                base = sent[0]
                instructions = resend
                stats.prospectiveResends += 1
            }
        }
        let last = sent[sent.count - 1]
        var newNum = last.num + 1
        if Self.same(stateContents(), last) {
            newNum = last.num
            sent[sent.count - 1].timestamp = now
        } else {
            sent.append(HostState(num: newNum, logLength: log.count, echoAck: echoAck, size: size, timestamp: now))
            if sent.count > 32 { sent.remove(at: sent.count - 16) }
        }
        stats.diffsSent += 1
        changedAt = nil
        return sendInstruction(old: base.num, new: newNum, diff: HostMessage.encode(instructions), now: now)
    }

    private func sendEmpty(now: UInt64) -> [Data] {
        let last = sent[sent.count - 1]
        let newNum = last.num + 1
        sent.append(HostState(num: newNum, logLength: last.logLength, echoAck: last.echoAck, size: last.size, timestamp: now))
        if sent.count > 32 { sent.remove(at: sent.count - 16) }
        return sendInstruction(old: assumedState(now: now).num, new: newNum, diff: Data(), now: now)
    }

    private func sendInstruction(old: UInt64, new: UInt64, diff: Data, now: UInt64) -> [Data] {
        let instruction = TransportInstruction(protocolVersion: 2, oldNum: old, newNum: new, ackNum: userNum,
                                               throwawayNum: sent[0].num, diff: diff)
        fragmentID += 1
        lastSendTime = now
        nextHeartbeat = now + 3000
        ackOwedSince = nil
        let payload = try! Zlib.compress(instruction.encoded())
        return Fragment.split(payload, id: fragmentID, maxContents: 1000).map { fragment in
            var reply = Packet.noTimestamp
            if let held = heldTimestamp, now - heldAt < 1000 {
                reply = held &+ UInt16(truncatingIfNeeded: now - heldAt)
                heldTimestamp = nil
            }
            seq += 1
            return codec.seal(Packet(seq: seq, direction: .toClient, timestamp: timestamp16(now), timestampReply: reply,
                                     payload: fragment.encoded))
        }
    }

    // MARK: Truth

    /// The program's screen: everything it printed, fed to a fresh SwiftTerm, with
    /// resizes replayed at the byte offsets where they happened.
    func referenceScreen(initialCols: Int = 80, initialRows: Int = 24) -> Terminal {
        let terminal = Terminal(delegate: SilentTerminalDelegate(), options: TerminalOptions(cols: initialCols, rows: initialRows, scrollback: 0))
        terminal.feed(byteArray: Array("\u{1b}[?1h".utf8))
        var offset = 0
        for resize in resizes {
            terminal.feed(byteArray: [UInt8](log.subdata(in: offset..<resize.offset)))
            terminal.resize(cols: resize.cols, rows: resize.rows)
            offset = resize.offset
        }
        terminal.feed(byteArray: [UInt8](log.subdata(in: offset..<log.count)))
        return terminal
    }
}
