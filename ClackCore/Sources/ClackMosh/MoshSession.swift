// The client side of mosh's state-synchronisation transport, as a pure state machine:
// datagrams and the clock go in, datagrams and host-screen updates come out. No I/O,
// no threads; `MoshTransport` drives it from one serial queue.
//
// Protocol facts relied on (the order of operations and the timing rules):
//
// Two independent streams of numbered states. Each side sends instructions
// "take state old_num to state new_num by applying diff", plus ack_num (the newest
// state of the OTHER stream it has) and throwaway_num (the oldest of its own states
// the peer may still be asked to diff against; the peer may forget older ones).
// State 0 is the initial empty state on both sides. New states get new_num =
// newest sent + 1; a retransmission of an identical state reuses its number.
//
// Up (client -> server): the user stream. The state is the sequence of user events
// (keystroke bytes, resizes) so far; a diff is the events appended since old_num.
// The first thing the reference client sends is its window size.
//
// Down (server -> client): the host stream. A diff is a HostMessage whose hostBytes are
// terminal output that redraws the old screen into the new one, plus an optional
// resize (when the screen size changed) and an echo ack (prediction only).
//
// Receiver rules: ignore an instruction whose new_num we already have; ignore one
// whose old_num we do not hold (this is what makes re-delivery idempotent); otherwise
// apply it, and from then on ack new_num.
//
// The server bases a new frame on the newest state it has sent if that was sent less
// than RTO + 100 ms ago, but it deliberately re-bases on the newest state the client has
// ACKED whenever that diff is under 1000 bytes and at most 100 bytes longer (a
// "prospective resend", so a lost frame does not matter).
//
// Which old_num values we can apply is decided by the caller (`holds`): HostScreens
// keeps every state received from the server's throwaway_num on (see HostScreens.swift). We never ack a state we did not apply, so a
// diff we cannot apply only costs latency: the server falls back to our acked state
// once its optimistic guesses expire (its RTO + 100 ms), or sooner after a re-ack.
//
// Because of the prospective resends above, how fast we ack decides how often we
// skip. With the reference client's 100 ms delayed ack we skipped about half of all
// frames while typing (worst echo ~220 ms on a ~7 ms LAN); and since the reference
// client does not hurry acks for EMPTY diffs (it can still use the older state), the
// server's first, empty state went unacked until the 3 s heartbeat and the first
// screen stalled ~3 s. So we deviate: every newly applied host state, empty or not,
// is acked at once, and a diff based on a state OLDER than ours (our ack was lost)
// triggers an immediate re-ack. Cost: one small upstream datagram per received frame
// (the server sends at most ~50 frames/s). On a LAN, skips then only follow real
// loss/reordering; on a slow link the server's frames still race our acks (a frame
// sent within ~1 RTT of the previous one is based on our previous state), which is
// what holding older states absorbs.
//
// Sender timing (what makes a well-behaved peer):
//   send interval = ceil(SRTT / 2) clamped to [20, 250] ms (about two frames per RTT)
//   RTO           = ceil(SRTT + 4 * RTTVAR) clamped to [50, 1000] ms
//   ack interval  = 3000 ms (an empty "heartbeat" instruction with a NEW state number)
//   ack delay     = 100 ms in the reference client (delayed ack after a non-empty
//                   diff); 0 here, see above. It is still the "probably received"
//                   grace period below.
//   min delay     = 1 ms for the client's own keystrokes (the server uses 8)
//   The peer is assumed to hold any state sent less than RTO + ack delay ago; older
//   unacked states fall back to the newest acked one. Retransmit at the frame rate
//   only while the peer was heard within the last 10 s; otherwise wait for timeouts.
//   Keep at most 32 sent states.
// Datagram size: the whole datagram must fit a 1280-octet path MTU minus the IP and
// UDP headers: 20 + 8 for IPv4, and for IPv6 a deliberately pessimistic 40 + 16
// (two minimum extension headers) + 8. If a send fails with EMSGSIZE, drop to 500.
// Shutdown: send new_num = 2^64-1 until the peer acks it, giving up after 16 tries or
//   10 s. When the peer sends state 2^64-1, ack it once and stop. (MoshClient bounds
//   this much tighter; see there.)
// Roaming: the client switches to a new local port when no round trip has succeeded
//   for 10 s (and it has not switched in the last 10 s). The server follows the
//   source address of any authentic, in-sequence datagram, so the client's packet
//   sequence numbers must keep increasing across sockets.

import Foundation

struct MoshTiming {
    static let sendIntervalMin: UInt64 = 20
    static let sendIntervalMax: UInt64 = 250
    static let ackInterval: UInt64 = 3000
    static let ackDelay: UInt64 = 100
    static let inputCoalesceDelay: UInt64 = 1
    static let shutdownRetries = 16
    static let retransmitIfHeardWithin: UInt64 = 10_000
    static let minRTO: UInt64 = 50
    static let maxRTO: UInt64 = 1000
    static let portHopInterval: UInt64 = 10_000
    static let maxRememberedStates = 32
}

final class MoshSession {
    static let protocolVersion: UInt32 = 2
    static let shutdownNum = UInt64.max
    /// Whole-datagram budget for a 1280-octet IPv4 path (minus IP and UDP headers).
    static let ipv4DatagramBudget = 1280 - 28
    /// The same for IPv6, with room for two minimal extension headers.
    static let ipv6DatagramBudget = 1280 - 64
    /// After the OS refuses a datagram as too big.
    static let fallbackDatagramBudget = 500

    /// Whole-datagram budget in use. Defaults to the smaller IPv6 one until the peer's
    /// address family is known.
    var datagramBudget = MoshSession.ipv6DatagramBudget
    var maxFragmentContents: Int { datagramBudget - DatagramCodec.overhead - Fragment.headerLength }

    struct Output {
        var datagrams: [Data] = []
        var host: [HostInstruction] = []
        /// The server announced shutdown (its shell exited).
        var remoteShutdown = false
        /// Set when a new host state was applied.
        var applied: Applied?
        /// The throwaway_num of an authentic instruction, applied or not: the oldest host
        /// state the server may still diff against, i.e. the newest of our acks it has.
        var throwaway: UInt64?
    }

    struct Applied {
        var oldNum: UInt64
        var newNum: UInt64
        /// The newest user-stream state the server had when it sent this.
        var serverAck: UInt64
        /// The oldest host state the server may still diff against.
        var throwaway: UInt64
    }

    struct Stats {
        var datagramsSent = 0
        var datagramsReceived = 0
        var rejectedDatagrams = 0
        var wrongDirection = 0
        var instructionsReceived = 0
        var diffsApplied = 0
        /// Non-empty diffs applied on top of a state older than the newest one we had.
        var diffsAppliedToOlderState = 0
        /// Diffs we could not apply because they were relative to a state we no longer hold.
        var diffsSkippedOldState = 0
        var duplicateStates = 0
        var versionMismatches = 0
        var heartbeatsSent = 0
    }

    private let codec: DatagramCodec
    private(set) var stats = Stats()
    /// How long to hold the ack for a newly applied host state. The reference client
    /// uses 100 ms; we ack at once (see the header for why and what it costs).
    var dataAckDelay: UInt64 = 0

    // Datagram layer
    private var nextSeq: UInt64 = 0
    private var expectedSeq: UInt64 = 0
    private var heldTimestamp: UInt16?
    private var heldAt: UInt64 = 0
    private(set) var srtt: Double = 1000
    private var rttvar: Double = 500
    private var haveRTTSample = false
    private(set) var heardFromServer = false
    /// When the last authentic datagram from the server arrived.
    private(set) var lastHeard: UInt64 = 0

    // Fragments. An instruction's fragment id is the sequence number of its first
    // datagram: unique for the key, like the sequence numbers (see Resume.swift), so a
    // resumed session never reuses an id the server may hold a partial instruction for.
    private var assembler = FragmentAssembler()

    /// A datagram about to be sealed, for `sendGate`.
    struct SendPlan {
        /// The highest sequence number it (and its sibling fragments) will use.
        var lastSeq: UInt64
        /// The user-stream state number it carries (2^64-1 for shutdown).
        var userNum: UInt64
        /// The host state it acknowledges.
        var ackNum: UInt64
        /// User events in the state it carries.
        var eventCount: Int
    }
    /// Consulted before anything is sealed; false = send nothing, now or later.
    var sendGate: ((SendPlan) -> Bool)?
    private(set) var sendBlocked = false
    /// New user-stream states get at least this number (a resumed session continues
    /// above every number an earlier process may have used).
    private var minNextNum: UInt64 = 0

    // User stream (what we send)
    private var events: [UserInstruction] = []   // one keystroke byte or one resize per entry
    private var eventsBase = 0                    // absolute index of events[0]
    private struct OutgoingState {
        var num: UInt64
        var timestamp: UInt64
        var eventCount: Int
    }
    private var outgoing: [OutgoingState]
    private var peerHolds = 0
    private var ackDue: UInt64
    private var frameDue: UInt64
    private var ackOwed = false
    private var inputWaitingSince: UInt64?
    private var lastNewHostState: UInt64 = 0
    private(set) var shutdownInProgress = false
    private var shutdownTries = 0
    private var shutdownStart: UInt64 = 0

    // Host stream (what we receive)
    private(set) var remoteNum: UInt64 = 0
    private var ackNum: UInt64 = 0
    private var lastAckSent: UInt64?

    // Roaming
    private var lastPortChoice: UInt64
    private var lastAckedRoundTrip: UInt64

    init(key: MoshKey, now: UInt64) throws {
        codec = try DatagramCodec(key: key)
        outgoing = [OutgoingState(num: 0, timestamp: now, eventCount: 0)]
        ackDue = now
        frameDue = now
        lastPortChoice = now
        lastAckedRoundTrip = now
    }

    // MARK: Resuming (the reasoning is in Resume.swift)

    /// What a later process needs to continue both streams of this session.
    struct Snapshot: Codable, Equatable {
        /// No datagram with this sequence number or a higher one has been sent.
        var nextSeq: UInt64
        var expectedSeq: UInt64
        /// The newest user state the server has acknowledged (it holds it: it is our
        /// throwaway_num), and every user event after it, acked or not.
        var ackedUserNum: UInt64
        var events: Data
        /// The highest user-state number sent.
        var lastUserNum: UInt64
        /// The newest host state applied (what we ack).
        var remoteNum: UInt64
        var datagramBudget: Int
    }

    /// Call only once nothing more will be sent (the session is frozen).
    func snapshot() -> Snapshot {
        let start = max(0, outgoing[0].eventCount - eventsBase)
        let pending = start < events.count ? Array(events[start...]) : []
        return Snapshot(nextSeq: nextSeq, expectedSeq: expectedSeq, ackedUserNum: outgoing[0].num,
                        events: UserMessage.encode(pending), lastUserNum: outgoing[outgoing.count - 1].num,
                        remoteNum: remoteNum, datagramBudget: datagramBudget)
    }

    /// Continues a session from `snapshot`, with sequence and user-state numbers at or above
    /// the given floors (and above anything the snapshot says was used).
    convenience init(key: MoshKey, now: UInt64, restoring snapshot: Snapshot, sequenceFloor: UInt64,
                     userStateFloor: UInt64) throws {
        try self.init(key: key, now: now)
        nextSeq = max(snapshot.nextSeq, sequenceFloor)
        expectedSeq = snapshot.expectedSeq
        outgoing = [OutgoingState(num: snapshot.ackedUserNum, timestamp: now, eventCount: 0)]
        for instruction in try UserMessage.decode(snapshot.events) {
            switch instruction {
            case .keystroke(let bytes): for byte in bytes { events.append(.keystroke(Data([byte]))) }
            case .resize: events.append(instruction)
            }
        }
        minNextNum = max(snapshot.lastUserNum &+ 1, userStateFloor)
        remoteNum = snapshot.remoteNum
        ackNum = snapshot.remoteNum
        datagramBudget = snapshot.datagramBudget
        // Retransmit at the frame rate while waiting for the server's first answer.
        lastNewHostState = now
    }

    /// User events held (acked or not) since the newest state the server acknowledged.
    var eventCount: Int { totalEvents }

    // MARK: Input from the app

    func queueKeystrokes(_ bytes: Data) {
        for byte in bytes { events.append(.keystroke(Data([byte]))) }
    }

    func queueResize(cols: Int, rows: Int) {
        events.append(.resize(width: Int32(clamping: cols), height: Int32(clamping: rows)))
    }

    func startShutdown(now: UInt64) {
        guard !shutdownInProgress else { return }
        shutdownInProgress = true
        shutdownStart = now
    }

    // MARK: Status

    var shutdownAcknowledged: Bool { outgoing.first?.num == Self.shutdownNum }
    /// The user-stream state number that newly queued input will travel in.
    var nextUserStateNum: UInt64 { freshNum }
    private var freshNum: UInt64 { max(outgoing[outgoing.count - 1].num &+ 1, minNextNum) }
    /// The newest of our states the server has acknowledged.
    var userStateAcked: UInt64 { outgoing[0].num }
    /// Last time a datagram from the server acknowledged one of our states.
    var lastRoundTrip: UInt64 { lastAckedRoundTrip }
    var ackedServerShutdown: Bool { lastAckSent == Self.shutdownNum }

    func shutdownTimedOut(now: UInt64) -> Bool {
        shutdownInProgress && (shutdownTries >= MoshTiming.shutdownRetries || now - shutdownStart >= MoshTiming.retransmitIfHeardWithin)
    }

    func shouldHopPort(now: UInt64) -> Bool {
        now - lastPortChoice > MoshTiming.portHopInterval && now - lastAckedRoundTrip > MoshTiming.portHopInterval
    }

    func notePortHop(now: UInt64) { lastPortChoice = now }

    var rto: UInt64 {
        let value = UInt64(max(0, (srtt + 4 * rttvar).rounded(.up)))
        return min(max(value, MoshTiming.minRTO), MoshTiming.maxRTO)
    }

    var sendInterval: UInt64 {
        let value = UInt64(max(0, (srtt / 2).rounded(.up)))
        return min(max(value, MoshTiming.sendIntervalMin), MoshTiming.sendIntervalMax)
    }

    /// Milliseconds until `tick` has something to do.
    func waitTime(now: UInt64) -> UInt64 {
        planTimers(now: now)
        let next = min(ackDue, frameDue)
        return next > now ? next - now : 0
    }

    // MARK: Receive

    /// `holds(old)` says whether the caller can apply a diff based on host state `old`.
    func receive(_ datagram: Data, now: UInt64, holds: ((UInt64) -> Bool)? = nil) -> Output {
        var output = Output()
        let packet: Packet
        do {
            packet = try codec.open(datagram)
        } catch {
            stats.rejectedDatagrams += 1
            return output
        }
        guard packet.direction == .toClient else {
            stats.wrongDirection += 1
            return output
        }
        stats.datagramsReceived += 1
        heardFromServer = true
        lastHeard = now

        if packet.seq >= expectedSeq {
            expectedSeq = packet.seq + 1
            if packet.timestamp != Packet.noTimestamp {
                heldTimestamp = packet.timestamp
                heldAt = now
            }
            if packet.timestampReply != Packet.noTimestamp {
                let sample = Double(UInt16(truncatingIfNeeded: Int(timestamp16(now)) - Int(packet.timestampReply)))
                if sample < 5000 {
                    if !haveRTTSample {
                        srtt = sample
                        rttvar = sample / 2
                        haveRTTSample = true
                    } else {
                        rttvar = 0.75 * rttvar + 0.25 * abs(srtt - sample)
                        srtt = 0.875 * srtt + 0.125 * sample
                    }
                }
            }
        }

        guard let fragment = Fragment(decoding: packet.payload),
              let assembled = assembler.add(fragment),
              let raw = try? Zlib.decompress(assembled),
              let instruction = try? TransportInstruction(decoding: raw)
        else { return output }
        stats.instructionsReceived += 1

        guard instruction.protocolVersion == Self.protocolVersion else {
            stats.versionMismatches += 1
            return output
        }
        output.throwaway = instruction.throwawayNum

        processAck(instruction.ackNum)
        lastAckedRoundTrip = max(lastAckedRoundTrip, outgoing[0].timestamp)

        if instruction.newNum == remoteNum {
            // Already have it; our ack may have been lost, so ack again soon.
            stats.duplicateStates += 1
            ackOwed = true
            return output
        }
        if instruction.newNum < remoteNum {
            // Older than what we show (reordered): nothing to gain from it.
            stats.duplicateStates += 1
            return output
        }
        let canApply = holds?(instruction.oldNum) ?? (instruction.oldNum == remoteNum)
        guard canApply else {
            stats.diffsSkippedOldState += 1
            // Based on an older state than ours: the server has not seen our ack yet
            // (lost, or still in flight). Re-ack now so it re-bases on what we hold.
            if instruction.oldNum < remoteNum { ackOwed = true }
            return output
        }
        guard let host = try? HostMessage.decode(instruction.diff) else { return output }

        if instruction.oldNum != remoteNum && !instruction.diff.isEmpty { stats.diffsAppliedToOlderState += 1 }
        output.applied = Applied(oldNum: instruction.oldNum, newNum: instruction.newNum,
                                 serverAck: instruction.ackNum, throwaway: instruction.throwawayNum)
        remoteNum = instruction.newNum
        ackNum = instruction.newNum
        lastNewHostState = now
        // Ack every new state at once, even an empty one: the server's next diff will be
        // based on whatever we acked, and we cannot apply diffs from older states.
        ackOwed = true
        if !instruction.diff.isEmpty { stats.diffsApplied += 1 }
        output.host = host
        output.remoteShutdown = instruction.newNum == Self.shutdownNum
        return output
    }

    private func processAck(_ ack: UInt64) {
        guard outgoing.contains(where: { $0.num == ack }) else { return }
        outgoing.removeAll { $0.num < ack }
        peerHolds = 0
    }

    // MARK: Send

    /// Sends whatever is due now: new user input, retransmissions, delayed acks, heartbeats.
    func tick(now: UInt64) -> [Data] {
        planTimers(now: now)
        guard now >= ackDue || now >= frameDue else { return [] }

        let current = totalEvents
        let base = outgoing[peerHolds].eventCount
        if current == base {
            var out: [Data] = []
            if now >= ackDue {
                out = sendBareInstruction(now: now)
                inputWaitingSince = nil
            }
            if now >= frameDue {
                frameDue = .max
                inputWaitingSince = nil
            }
            return out
        }
        inputWaitingSince = nil
        return sendDiff(now: now)
    }

    private var totalEvents: Int { eventsBase + events.count }

    private func planTimers(now: UInt64) {
        estimatePeerHolding(now: now)
        dropAcknowledgedEvents()

        if ackOwed && ackDue > now + dataAckDelay {
            ackDue = now + dataAckDelay
        }
        let current = totalEvents
        let heardRecently = lastNewHostState + MoshTiming.retransmitIfHeardWithin > now
        if current != outgoing[outgoing.count - 1].eventCount {
            if inputWaitingSince == nil { inputWaitingSince = now }
            frameDue = max(inputWaitingSince! + MoshTiming.inputCoalesceDelay, outgoing[outgoing.count - 1].timestamp + sendInterval)
        } else if current != outgoing[peerHolds].eventCount && heardRecently {
            frameDue = outgoing[outgoing.count - 1].timestamp + sendInterval
            if let inputWaitingSince { frameDue = max(frameDue, inputWaitingSince + MoshTiming.inputCoalesceDelay) }
        } else if current != outgoing[0].eventCount && heardRecently {
            frameDue = outgoing[outgoing.count - 1].timestamp + rto + MoshTiming.ackDelay
        } else {
            frameDue = .max
        }
        if shutdownInProgress || ackNum == Self.shutdownNum {
            ackDue = outgoing[outgoing.count - 1].timestamp + sendInterval
        }
    }

    /// The newest state we can assume the server holds: acked, or sent recently enough.
    private func estimatePeerHolding(now: UInt64) {
        peerHolds = 0
        var i = 1
        while i < outgoing.count {
            if now - outgoing[i].timestamp < rto + MoshTiming.ackDelay {
                peerHolds = i
            } else {
                break
            }
            i += 1
        }
    }

    private func dropAcknowledgedEvents() {
        let keepFrom = outgoing[0].eventCount
        if keepFrom > eventsBase {
            events.removeFirst(keepFrom - eventsBase)
            eventsBase = keepFrom
        }
    }

    /// One shutdown instruction right now, whatever the timers say (used when the
    /// transport is dropped without close and cannot wait for an ack).
    func shutdownDatagrams(now: UInt64) -> [Data] {
        startShutdown(now: now)
        planTimers(now: now)
        return sendBareInstruction(now: now)
    }

    private func sendBareInstruction(now: UInt64) -> [Data] {
        let oldNum = outgoing[peerHolds].num
        let newNum = shutdownInProgress ? Self.shutdownNum : freshNum
        remember(OutgoingState(num: newNum, timestamp: now, eventCount: totalEvents))
        let out = sendInstruction(diff: Data(), oldNum: oldNum, newNum: newNum, now: now)
        stats.heartbeatsSent += 1
        ackDue = now + MoshTiming.ackInterval
        frameDue = .max
        return out
    }

    private func sendDiff(now: UInt64) -> [Data] {
        let oldNum = outgoing[peerHolds].num
        let current = totalEvents
        let diff = UserMessage.encode(coalesced(from: outgoing[peerHolds].eventCount))
        var newNum = current == outgoing[outgoing.count - 1].eventCount ? outgoing[outgoing.count - 1].num : freshNum
        if shutdownInProgress { newNum = Self.shutdownNum }
        if newNum == outgoing[outgoing.count - 1].num {
            outgoing[outgoing.count - 1].timestamp = now
        } else {
            remember(OutgoingState(num: newNum, timestamp: now, eventCount: current))
        }
        let out = sendInstruction(diff: diff, oldNum: oldNum, newNum: newNum, now: now)
        peerHolds = outgoing.count - 1
        ackDue = now + MoshTiming.ackInterval
        frameDue = .max
        return out
    }

    /// Events since `start`, with consecutive keystroke bytes merged into one instruction.
    private func coalesced(from start: Int) -> [UserInstruction] {
        var result: [UserInstruction] = []
        for event in events[(start - eventsBase)...] {
            if case .keystroke(let byte) = event, case .keystroke(let previous)? = result.last {
                result[result.count - 1] = .keystroke(previous + byte)
            } else {
                result.append(event)
            }
        }
        return result
    }

    private func remember(_ state: OutgoingState) {
        outgoing.append(state)
        if outgoing.count > MoshTiming.maxRememberedStates {
            // Keep the acked state and the recent ones; forget one from the middle.
            outgoing.remove(at: outgoing.count / 2)
        }
    }

    private func sendInstruction(diff: Data, oldNum: UInt64, newNum: UInt64, now: UInt64) -> [Data] {
        let chaffLength = Int.random(in: 0...16)
        var chaff = Data(count: chaffLength)
        for i in 0..<chaffLength { chaff[i] = UInt8.random(in: 0...255) }
        let instruction = TransportInstruction(
            protocolVersion: Self.protocolVersion, oldNum: oldNum, newNum: newNum, ackNum: ackNum,
            throwawayNum: outgoing[0].num, diff: diff, chaff: chaff
        )
        // compress() only fails on allocation failure.
        let payload = (try? Zlib.compress(instruction.encoded())) ?? Data()
        let fragments = Fragment.split(payload, id: nextSeq, maxContents: maxFragmentContents)
        if let gate = sendGate {
            let plan = SendPlan(lastSeq: nextSeq + UInt64(fragments.count) - 1, userNum: newNum, ackNum: ackNum,
                                eventCount: outgoing.first { $0.num == newNum }?.eventCount ?? totalEvents)
            guard !sendBlocked, gate(plan) else {
                sendBlocked = true
                return []
            }
        }
        if newNum == Self.shutdownNum { shutdownTries += 1 }
        let datagrams = fragments.map { seal($0.encoded, now: now) }
        lastAckSent = ackNum
        ackOwed = false
        stats.datagramsSent += datagrams.count
        return datagrams
    }

    private func seal(_ payload: Data, now: UInt64) -> Data {
        var reply = Packet.noTimestamp
        if let held = heldTimestamp, now - heldAt < 1000 {
            reply = held &+ UInt16(truncatingIfNeeded: now - heldAt)
            heldTimestamp = nil
        }
        let packet = Packet(seq: nextSeq, direction: .toServer, timestamp: timestamp16(now),
                            timestampReply: reply, payload: payload)
        nextSeq += 1
        return codec.seal(packet)
    }
}
