import Foundation
import SwiftTerm
@testable import ClackMosh

/// The server side of the mosh protocol, in-process and clock-driven, for offline tests.
/// It follows the sender and receiver rules listed in MoshSession.swift's header from the
/// server's point of view, and the echo-ack rule from Prediction.swift's. Its "screen" is
/// the byte log the fake program printed, so a diff from any state is just the log
/// suffix since that state (plus echo ack and resize), which is exactly applicable to
/// that state's screen.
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
    private var userEventCount = 0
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
        appendOutput(app.start(), now: now)
    }

    // MARK: Receive

    func receive(_ datagram: Data, now: UInt64) {
        guard !paused, let packet = try? codec.open(datagram), packet.direction == .toServer else { return }
        if packet.seq >= expectedSeq {
            expectedSeq = packet.seq + 1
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
        if instruction.newNum == userNum {
            ackOwedSince = ackOwedSince ?? now
            return
        }
        guard instruction.newNum > userNum, let oldCount = userStates[instruction.oldNum],
              let events = try? UserMessage.decode(instruction.diff) else {
            stats.userDiffsSkipped += 1
            return
        }
        // Expand coalesced keystrokes into single events to count like the client does.
        var flat: [UserInstruction] = []
        for event in events {
            if case .keystroke(let keys) = event { for b in keys { flat.append(.keystroke(Data([b]))) } } else { flat.append(event) }
        }
        let newCount = oldCount + flat.count
        let fresh = newCount > userEventCount ? Array(flat.suffix(newCount - userEventCount)) : []
        userEventCount = max(userEventCount, newCount)
        userStates[instruction.newNum] = newCount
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
        guard !paused else { return [] }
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
        var next = nextHeartbeat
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
            if sent.count > 32 { sent.remove(at: sent.count / 2) }
        }
        stats.diffsSent += 1
        changedAt = nil
        return sendInstruction(old: base.num, new: newNum, diff: HostMessage.encode(instructions), now: now)
    }

    private func sendEmpty(now: UInt64) -> [Data] {
        let last = sent[sent.count - 1]
        let newNum = last.num + 1
        sent.append(HostState(num: newNum, logLength: last.logLength, echoAck: last.echoAck, size: last.size, timestamp: now))
        if sent.count > 32 { sent.remove(at: sent.count / 2) }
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

/// A scripted program behind the fake server's pty: a line-editing shell with a few
/// commands that exercise the prediction engine.
///   pw         password prompt (no echo) until Enter
///   vi         full-screen editor: i = insert, ESC = leave insert, :q Enter = quit
///   slow       echo of the next line's characters arrives 400 ms late
///   bg [N]     N ms (150) later prints a job notice and redraws the line (like bash)
///   jump N     N ms later moves the cursor elsewhere (row 12, col 30)
///   rewrite N  N ms later redraws the line with "!!" after it (over cells we predict)
///   seq N      prints N numbered lines
///   ec<Tab>    completes to "echo "
///   ^U         kills the line
final class FakeShell {
    private(set) var cols: Int
    private(set) var rows: Int
    private var line: [Character] = []
    private var pos = 0
    private enum Mode { case shell, password, vi, viInsert, viCommand }
    private var mode: Mode = .shell
    private var viCol = 0
    private var slowEcho = false
    private var timed: [(at: UInt64, bytes: () -> Data)] = []
    private var pendingEscape: [UInt8] = []

    let prompt = "$ "

    init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }

    func start() -> Data { Data(prompt.utf8) }

    func resize(cols: Int, rows: Int) -> Data {
        self.cols = cols
        self.rows = rows
        // Redraw everything, like a shell or editor on SIGWINCH.
        if mode == .shell || mode == .password {
            return Data(("\u{1b}[H\u{1b}[2J" + prompt + (mode == .shell ? String(line) : "")).utf8)
        }
        return Data(viScreen().utf8)
    }

    func tick(now: UInt64) -> Data {
        var out = Data()
        timed.sort { $0.at < $1.at }
        while let first = timed.first, first.at <= now {
            timed.removeFirst()
            out.append(first.bytes())
        }
        return out
    }

    func nextWake(now: UInt64) -> UInt64? { timed.map(\.at).min() }

    func input(_ bytes: Data, now: UInt64) -> Data {
        var out = ""
        for byte in [UInt8](bytes) {
            if !pendingEscape.isEmpty || byte == 0x1b {
                pendingEscape.append(byte)
                if let key = escapeKey() { out += handle(escape: key) }
                continue
            }
            out += handle(byte: byte, now: now)
        }
        // A lone ESC (vi) is complete at the end of a chunk.
        if pendingEscape == [0x1b] {
            pendingEscape.removeAll()
            out += handle(escape: "ESC")
        }
        if slowEcho && mode == .shell && !out.isEmpty && !out.contains("\r\n") {
            let delayed = Data(out.utf8)
            timed.append((now + 400, { delayed }))
            return Data()
        }
        return Data(out.utf8)
    }

    private func escapeKey() -> String? {
        let seq = pendingEscape
        if seq.count >= 3, seq[1] == UInt8(ascii: "[") || seq[1] == UInt8(ascii: "O") {
            pendingEscape.removeAll()
            switch seq[2] {
            case UInt8(ascii: "C"): return "RIGHT"
            case UInt8(ascii: "D"): return "LEFT"
            default: return "OTHER"
            }
        }
        if seq.count >= 2, seq[1] != UInt8(ascii: "[") && seq[1] != UInt8(ascii: "O") {
            pendingEscape.removeAll()
            return "OTHER"
        }
        return nil
    }

    private func handle(escape key: String) -> String {
        switch mode {
        case .viInsert where key == "ESC":
            mode = .vi
            viCol = max(viCol - 1, 0)
            return "\u{1b}[\(rows);1H\u{1b}[K\u{1b}[1;\(viCol + 1)H"
        case .shell where key == "LEFT":
            guard pos > 0 else { return "\u{07}" }
            pos -= 1
            return "\u{8}"
        case .shell where key == "RIGHT":
            guard pos < line.count else { return "\u{07}" }
            pos += 1
            return String(line[pos - 1])
        default:
            return ""
        }
    }

    private func handle(byte: UInt8, now: UInt64) -> String {
        switch mode {
        case .password:
            if byte == 0x0d { mode = .shell; return "\r\nok\r\n" + prompt }
            return ""
        case .vi, .viCommand:
            return viNormal(byte)
        case .viInsert:
            if (0x20...0x7e).contains(byte) {
                viCol += 1
                return String(Character(UnicodeScalar(byte)))
            }
            return ""
        case .shell:
            return shell(byte, now: now)
        }
    }

    private func shell(_ byte: UInt8, now: UInt64) -> String {
        switch byte {
        case 0x0d:
            let command = String(line)
            line = []
            pos = 0
            return "\r\n" + run(command, now: now)
        case 0x7f:
            guard pos > 0 else { return "\u{07}" }
            line.remove(at: pos - 1)
            pos -= 1
            let rest = String(line[pos...])
            return "\u{8}" + rest + " " + String(repeating: "\u{8}", count: rest.count + 1)
        case 0x09:
            if String(line) == "ec" {
                line += Array("ho ")
                pos = line.count
                return "ho "
            }
            return "\u{07}"
        case 0x15:
            line = []
            pos = 0
            return "\r\u{1b}[K" + prompt
        case 0x20...0x7e:
            let ch = Character(UnicodeScalar(byte))
            line.insert(ch, at: pos)
            pos += 1
            let rest = String(line[pos...])
            return String(ch) + rest + String(repeating: "\u{8}", count: rest.count)
        default:
            return ""
        }
    }

    private func run(_ command: String, now: UInt64) -> String {
        let words = command.split(separator: " ")
        slowEcho = false
        switch words.first {
        case "pw"?:
            mode = .password
            return "Password: "
        case "vi"?:
            // Like mosh-server: the client never sees the alternate screen, only redraws.
            mode = .vi
            viCol = 0
            return viScreen()
        case "slow"?:
            slowEcho = true
            return prompt
        case "bg"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { [unowned self] in Data(("\r\n[1]+  Done\r\n" + self.prompt + String(self.line)).utf8) }))
            return prompt
        case "jump"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { Data("\u{1b}[12;30H".utf8) }))
            return prompt
        case "rewrite"?:
            let delay = words.count > 1 ? UInt64(words[1]) ?? 150 : 150
            timed.append((now + delay, { [unowned self] in Data(("\r\u{1b}[K" + self.prompt + String(self.line) + "!!\u{8}\u{8}").utf8) }))
            return prompt
        case "seq"?:
            let n = words.count > 1 ? Int(words[1]) ?? 1 : 1
            return (1...max(n, 1)).map { "line \($0)\r\n" }.joined() + prompt
        case "echo"?:
            return words.dropFirst().joined(separator: " ") + "\r\n" + prompt
        case nil:
            return prompt
        default:
            return "\(words[0]): command not found\r\n" + prompt
        }
    }

    private func viScreen() -> String {
        var s = "\u{1b}[H\u{1b}[2J"
        for row in 1..<rows { s += "\u{1b}[\(row + 1);1H~" }
        return s + "\u{1b}[1;\(viCol + 1)H"
    }

    private var viColon = false

    private func viNormal(_ byte: UInt8) -> String {
        if viColon {
            if byte == UInt8(ascii: "q") { return "q" }
            if byte == 0x0d {
                viColon = false
                mode = .shell
                return "\u{1b}[H\u{1b}[2J" + prompt
            }
            return ""
        }
        switch byte {
        case UInt8(ascii: "i"):
            mode = .viInsert
            return "\u{1b}[\(rows);1H-- INSERT --\u{1b}[1;\(viCol + 1)H"
        case UInt8(ascii: ":"):
            viColon = true
            return "\u{1b}[\(rows);1H:"
        default:
            return ""
        }
    }
}
