import Foundation
import ClackMosh
import ClackTransport

// The mosh side of resumable sessions: the only place besides CarrierConnectors and
// CarrierFeatures that names MoshTransport.

extension MoshTransport: ResumableTransport {
    func suspendForResume() async throws -> ResumeTicket {
        let snapshot = try await suspend(store: KeychainResumeStore.shared)
        // Encoding plain fields and Data cannot fail; the transport is frozen either way.
        let data = (try? JSONEncoder().encode(snapshot)) ?? Data()
        return ResumeTicket(sessionID: snapshot.sessionID, snapshot: data, cols: snapshot.cols, rows: snapshot.rows)
    }
}

/// Why a resume failed, sorted the way the library's documentation asks the app to act.
enum ResumeFailure: Equatable {
    /// `noAnswer`: keep the snapshot; it may still work later.
    case unreachable
    /// `sessionEnded`: the server says the session is over.
    case ended
    /// `serverRejected`: the server answered as some other state of the session.
    case rejected
    /// `snapshotStale`: the session moved on since this snapshot was taken.
    case stale
    /// `snapshotInvalid`: the snapshot or its secret can't be used.
    case unreadable
    /// `storeFailed`: the Keychain refused the numbers the session needed; it ends.
    case storeFailed
    /// Anything else (treated like `unreachable`: nothing says the session is gone).
    case other(String)
}

/// Continues stored sessions (a fake in tests).
protocol ResumeEngine: Sendable {
    func resume(snapshot: Data, size: TerminalSize, contactTimeout: Double) async throws -> any TerminalTransport
    func classify(_ error: Error) -> ResumeFailure
}

struct MoshResumeEngine: ResumeEngine {
    func resume(snapshot: Data, size: TerminalSize, contactTimeout: Double) async throws -> any TerminalTransport {
        let decoded: MoshResumeSnapshot
        do {
            decoded = try JSONDecoder().decode(MoshResumeSnapshot.self, from: snapshot)
        } catch {
            throw MoshResumeError.snapshotInvalid("the snapshot file can't be read")
        }
        let options = MoshConnectOptions(predictionDisplay: PredictionDisplay(AppSettings.predictionMode()),
                                         simulatedOneWayDelay: LaunchOptions.moshDelay)
        return try await MoshTransport.resume(snapshot: decoded, size: size, store: KeychainResumeStore.shared,
                                              options: options, contactTimeout: contactTimeout)
    }

    func classify(_ error: Error) -> ResumeFailure {
        guard let error = error as? MoshResumeError else {
            return .other((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
        switch error {
        case .noAnswer: return .unreachable
        case .sessionEnded: return .ended
        case .serverRejected: return .rejected
        case .snapshotStale: return .stale
        case .snapshotInvalid: return .unreadable
        case .storeFailed: return .storeFailed
        case .notResumable(let why): return .other(why)
        case .suspended: return .other("suspended")
        }
    }
}

extension MoshResumeError: @retroactive LocalizedError {
    /// Plain words, for a session that ends with one of these (the ended card).
    public var errorDescription: String? {
        switch self {
        case .storeFailed:
            return "The session stopped: Clack couldn't save its keys to the Keychain, and sending more without them could be unsafe. Log in again."
        case .noAnswer:
            return "The server didn't answer."
        case .sessionEnded:
            return "The session has ended on the server."
        case .serverRejected:
            return "The server no longer has this session as Clack left it."
        case .snapshotStale:
            return "This session was continued elsewhere since it was saved."
        case .snapshotInvalid:
            return "The saved session can't be read."
        case .notResumable(let why):
            return "The session can't be suspended: \(why)."
        case .suspended:
            return "The session is suspended."
        }
    }
}
