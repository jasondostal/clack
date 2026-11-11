import Foundation
import ClackTransport

// Sessions that outlive the app's process, carrier-agnostic. A transport that can freeze
// its session and have it continued later (mosh: see ClackMosh's Resume.swift) offers
// `ResumableTransport`; the terminal screen shows the frozen screen meanwhile and never
// knows which carrier it is. SSH sessions do not offer it: they end when iOS suspends
// the app, and nothing in the UI says otherwise.

/// A transport whose session can be frozen, then continued by a new transport, in this
/// process or a later one.
protocol ResumableTransport: TerminalTransport {
    /// Freezes the session for good and returns what continuing it needs. After it returns
    /// this transport never sends again and its events end (the session lives on at the
    /// server). Throws, and keeps running, when the session cannot be suspended.
    func suspendForResume() async throws -> ResumeTicket
}

/// What continuing a suspended session needs, besides the secret the carrier keeps in
/// the Keychain itself.
struct ResumeTicket: Equatable, Sendable {
    /// Names the session's stored secret (and its snapshot file).
    var sessionID: UUID
    /// The carrier's snapshot, opaque to everything but that carrier.
    var snapshot: Data
    /// The server's screen size when it was taken.
    var cols: Int
    var rows: Int
}

/// Why a suspended session could not be continued, in the user's terms. Shown on the
/// terminal in place of the ended card.
struct ResumeIssue: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The server did not answer: the session may still be there. Try again, start
        /// fresh, or go back (it stays listed on the hosts screen).
        case unreachable
        /// The session is over or cannot be continued; nothing of it is kept. Log in again.
        case gone
    }

    var kind: Kind
    var title: String
    var message: String
}

/// The session refused to suspend: it isn't running over a resumable carrier.
struct NotResumable: Error, Equatable {}
