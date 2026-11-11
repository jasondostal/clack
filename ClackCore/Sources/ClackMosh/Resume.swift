// Resumable sessions: continue a mosh session from a new process (the app was suspended,
// then killed by iOS) without logging in again. Stock mosh clients cannot do this.
//
// Protocol facts relied on (from mosh's source, as observable behaviour):
// - The server's host-stream sender keeps a list of sent states. Its first entry is the
//   newest state the client has acknowledged: an ack (ack_num) for a state still in the
//   list drops every older one; an ack for a state no longer in it is ignored. The list is
//   capped at 32: past that, the entry 16 from the end is erased, so the acknowledged state
//   and the states sent right after it are never erased while the client is silent.
//   throwaway_num in every server instruction is that first entry's number.
// - The base of each new diff is the newest sent state that was sent less than RTO +
//   100 ms ago (scanning from the acknowledged one), else the acknowledged state; small
//   diffs may be rebased on the acknowledged state anyway ("prospective resend"). So once
//   the client has been silent for more than ~1.1 s, every diff is based on the newest
//   state whose ack reached the server.
// - The server sends only while it knows the client's address: 40 s after it last heard
//   from the client it "detaches" and sends nothing (no heartbeats). Any authentic
//   datagram with a sequence number at or above the next one it expects re-attaches it, to
//   that datagram's source address (which is how roaming works). Datagrams with lower
//   numbers are still authenticated, decrypted and processed, but do not move the address
//   or feed the RTT estimate. There is no replay window and no other check of sequence
//   numbers.
// - The sequence number is the AES-OCB nonce (with the direction bit). mosh's own client
//   counts it from 0 in each process and never persists it: a stock client that resumed
//   would reuse nonces.
// - User stream at the server: a new user state is applied only if its number is not
//   already held and its base (old_num) is; the states it holds start at the client's
//   throwaway_num. The keystrokes handed to the program are the new state's events beyond
//   those of the last state it processed, which must be a prefix of the new one (the
//   server asserts this). A new state number the server already holds is ignored, whatever
//   it carries.
// - The server reassembles one instruction at a time; a fragment with a new id discards
//   the partial one, and a repeated fragment of the current id must be identical.
// - The server exits after MOSH_SERVER_NETWORK_TMOUT seconds without a new user state from
//   the client (our bootstrap sets 7 days); with that unset it waits forever. A client
//   heartbeat (every 3 s while connected) is a new user state.
// - Scrollback is not part of mosh's state: the server's screen is just the visible rows.
//
// Design: what a snapshot must hold, and when it is consistent.
// After the client falls silent, the server diffs against its acknowledged state F (its
// throwaway_num). F only moves forward and only to a state the client acked, so while the
// client sends nothing, F stays within [T, A]: T = the newest throwaway_num the client has
// seen, A = the newest state it has acked. HostScreens holds every state applied from the
// server's throwaway_num on (plus their path from a base state), so a snapshot of it holds
// every possible F, unless keeping the tree small ever dropped one (then suspend refuses).
// If the client returns within RTO + 100 ms of the server's last frame, the diff may be
// based on a newer state it never acked; if we hold it we apply it, otherwise we skip it
// and re-ack, and the server falls back to F at once. Either way the next diff applies to
// a state the snapshot holds, and the screen we show is exactly a state the server had.
//
// The ordering that makes this hold by construction: `suspend(store:)` freezes the
// transport. After it, that transport never sends another datagram (no ack, no keystroke,
// no shutdown, not even from deinit), so nothing newer than the snapshot can be acked or
// typed. To continue, even in the same process, the app creates a new transport from the
// snapshot. There is no way to keep using a transport whose snapshot has been taken (if the
// store cannot save the secret, suspend throws and the transport goes on as if nothing
// happened: nothing was sent in between). The secret only ever travels between the library
// and the store: `resume` reads the newest one itself, so an app cannot hand it an outdated
// one (with outdated sequence floors).
//
// Divergence. A resumed transport changes what the server holds as soon as it sends a new
// user event (a key, a resize) or acks a host state the snapshot does not hold. Resuming
// from the same snapshot after that would send user states that do not extend what the
// server processed (it asserts: it would abort, or drop keys) or wait for diffs from a
// state it cannot have. So before the first such datagram leaves, the transport records a
// new generation in the store; a snapshot whose generation is not the stored one is
// refused (`snapshotStale`). Before divergence, a resume that failed (no network) leaves the
// snapshot usable for another try. Divergence never happens before the server has
// answered: a resize to a new window size waits for the first answer.
//
// Nonces. A resumed transport sends no datagram whose sequence number the previous process
// may have used, whatever instant that process died at:
// - a transport that took a snapshot is frozen, so every number it used is below the
//   snapshot's next sequence number;
// - a resumed transport reserves numbers in blocks: before sending a datagram that would
//   use a number at or above the stored floor, it stores a higher floor and only then
//   seals. Every number it ever used is below the floor stored before it was used, so a
//   kill at any instant leaves a stored floor above everything sent; the next resume starts
//   at the stored floor (or the snapshot's, if higher). If the store fails, nothing is sent.
// User-state numbers are reserved the same way (a retry must not reuse a number the server
// already holds with other content: it would ignore the new content). Fragment ids are the
// first datagram's sequence number, so they are unique too. Jumping forward is also what
// makes the server follow us to the new process's socket (address updates need a sequence
// number at or above the expected one).
//
// Failures, in bounded time. A resumed transport waits for the server's first applicable
// state for `contactTimeout` (15 s by default), resending at the frame rate. No authentic
// datagram by then: `noAnswer` (the server exited, timed out, was rebooted, or something
// drops UDP). Authentic datagrams but no state we hold: `serverRejected`, without waiting
// for the bound as soon as a server frame shows a throwaway_num newer than anything we hold
// (some other process acked it; such a server cannot apply our user state either, so its
// next frame is its 3 s heartbeat). A server that is shutting down (signalled, or its
// network timeout fired while it still knew our address) answers with its shutdown state:
// we ack it, so it exits, and fail with `sessionEnded`. Until the first applicable state
// the transport shows the snapshot's screen, which is a state the server really had; it
// never applies a diff to a state it does not hold.

import Foundation
import ClackTransport

/// The secret half of a suspended session, which only `MoshResumeStore` handles: keep it in
/// the Keychain (e.g. kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly), one item per
/// session, each save replacing the last.
public struct MoshResumeSecret: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version: Int
    /// Identifies the session across resumes (made at connect).
    public var sessionID: UUID
    /// The session key, as mosh-server printed it (22 base64 characters).
    public var key: String
    /// Bumped when a resumed session first sends something its snapshot did not have; a
    /// snapshot of another generation is refused.
    public var generation: UInt64
    /// No datagram with a sequence number at or above this was ever sent with this key.
    public var sequenceFloor: UInt64
    /// No user-stream state numbered at or above this was ever sent.
    public var userStateFloor: UInt64
}

/// The bulk of a suspended session (no key): what `suspend(store:)` returns. Keep it in a
/// file with data protection (e.g. NSFileProtectionCompleteUntilFirstUserAuthentication);
/// `resume(snapshot:size:store:)` pairs it with the store's secret of the same session.
public struct MoshResumeSnapshot: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version: Int
    public var sessionID: UUID
    public var generation: UInt64
    public var takenAt: Date
    /// The host name the session was opened to (for display).
    public var hostname: String
    /// Where UDP goes: the address the SSH login reached (or the host name), and the port.
    public var host: String
    public var port: UInt16
    public var serverPID: Int?
    /// The server's screen size when the snapshot was taken.
    public var cols: Int
    public var rows: Int
    /// Everything else (screens, stream numbers, unacknowledged input), compressed.
    var state: Data
}

struct MoshSuspendedSession: Sendable, Equatable {
    var secret: MoshResumeSecret
    var snapshot: MoshResumeSnapshot
}

/// Where suspended sessions keep their secret (the key, and the numbers a resumed session
/// has reserved). The library is the only reader and writer; the app provides storage.
public protocol MoshResumeStore: AnyObject, Sendable {
    /// The stored secret of `sessionID`, if any.
    func load(sessionID: UUID) throws -> MoshResumeSecret?
    /// Replace the stored secret of `secret.sessionID` with this one. Called on the
    /// transport's queue (by `suspend`, and by a resumed transport before any datagram
    /// that relies on it leaves); return only once it is durable (a Keychain write is).
    /// Throw if it could not be stored: a resumed transport then sends nothing more and
    /// closes with `MoshResumeError.storeFailed`; `suspend` throws and leaves the session
    /// running.
    func save(_ secret: MoshResumeSecret) throws
}

public enum MoshResumeError: Error, Equatable, Sendable {
    /// `suspend()`: there is nothing to resume (not connected yet, closing, ended), or the
    /// states the server may diff against are not all held.
    case notResumable(String)
    /// The snapshot cannot be read, or the store has no secret for it.
    case snapshotInvalid(String)
    /// The session has moved on since this snapshot (another resume of it sent input).
    case snapshotStale
    /// The server never answered within the bound: it has exited or timed out, or UDP to
    /// it is blocked. Offer a fresh login.
    case noAnswer
    /// The server answered, but never with a state this snapshot holds. Offer a fresh login.
    case serverRejected
    /// The server answered that the session is over: its program exited, it was signalled
    /// (mosh-server shuts down cleanly on SIGTERM), or it timed out while we were away.
    case sessionEnded
    /// The store refused to save the numbers the session was about to use.
    case storeFailed(String)
    /// The reason a suspended transport's event stream ends.
    case suspended
}

enum ResumeSnapshotError: Error {
    case inconsistent(String)
}

/// Everything a resumed client continues from (the snapshot's compressed `state`).
struct ClientSnapshot: Codable, Equatable {
    var session: MoshSession.Snapshot
    var screens: HostScreens.Snapshot
    var echoAck: UInt64
    var datagramBudget: Int

    func packed() throws -> Data { try Zlib.compress(JSONEncoder().encode(self)) }
    static func unpacked(_ data: Data) throws -> ClientSnapshot {
        try JSONDecoder().decode(ClientSnapshot.self, from: Zlib.decompress(data))
    }
}

/// A resumed client's bookkeeping: reservations and divergence, checked before every
/// datagram is sealed (MoshSession.sendGate), and the bound on the first answer.
final class ResumeControl {
    /// Sequence numbers reserved per store write: ~20 min of the busiest typing.
    static let sequenceBlock: UInt64 = 1 << 16
    static let userStateBlock: UInt64 = 1 << 14

    private(set) var secret: MoshResumeSecret
    private let store: MoshResumeStore
    /// The newest host state the snapshot holds, and how many user events it had.
    let snapshotNewest: UInt64
    let snapshotEvents: Int
    let deadline: UInt64
    private(set) var diverged = false
    private(set) var failure: MoshResumeError?
    /// The server answered with a state we could apply.
    var resumed = false

    init(secret: MoshResumeSecret, store: MoshResumeStore, snapshotNewest: UInt64, snapshotEvents: Int, deadline: UInt64) {
        self.secret = secret
        self.store = store
        self.snapshotNewest = snapshotNewest
        self.snapshotEvents = snapshotEvents
        self.deadline = deadline
    }

    /// Records what `plan` needs before it may be sent; false = do not send.
    func allow(_ plan: MoshSession.SendPlan) -> Bool {
        guard failure == nil else { return false }
        var next = secret
        if plan.lastSeq >= next.sequenceFloor {
            next.sequenceFloor = plan.lastSeq + 1 + Self.sequenceBlock
        }
        if plan.userNum != MoshSession.shutdownNum, plan.userNum >= next.userStateFloor {
            next.userStateFloor = plan.userNum + 1 + Self.userStateBlock
        }
        if !diverged && (plan.ackNum > snapshotNewest || plan.eventCount > snapshotEvents) {
            next.generation += 1
        }
        if next != secret {
            do {
                try store.save(next)
            } catch {
                failure = .storeFailed(String(describing: error))
                return false
            }
            if next.generation != secret.generation { diverged = true }
            secret = next
        }
        return true
    }

    func fail(_ error: MoshResumeError) {
        if failure == nil { failure = error }
    }
}
