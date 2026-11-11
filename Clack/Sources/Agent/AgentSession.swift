import Combine
import Foundation
import ClackSSH
import ClackTransport

// SSH agent forwarding in the app: which keys a host's session offers, who decides about
// each signature, and what the user sees (the Allow card, the indicator, a toast for each
// use). The protocol itself is ClackSSH's (SSHAgent.swift); this is the policy.
//
// Defaults, all on the safe side: off for every host until turned on in its editor; the
// keys offered are only the one the host signs in with, plus any the user picked for that
// host; each signature asks first (Allow / Deny / Allow for this session) unless the host
// is set to allow while connected; a Secure Enclave key made with "Ask each time" asks
// with Face ID instead of the card, every time, whatever the host's setting; an unanswered
// card is denied after 60 s; every use is shown, and kept in the session's use log.

/// The task's forwarding for the session being connected, read by the SSH carrier
/// (`CarrierConnectors.live`). Set by `HostConnector.connect` around the target's own
/// connect only: never around a jump host's, never for Files, never for mosh.
enum AgentForwardingContext {
    @TaskLocal static var current: SSHAgentForwarding?
}

/// What happens with one signature request.
enum AgentDecision: Equatable {
    /// Sign without asking (the host allows while connected, or this session was allowed).
    case allow
    /// Show the card and wait.
    case ask
    /// The key asks for Face ID itself: no card, the system prompt is the question.
    case systemPrompt
}

enum AgentPolicy {
    /// An unanswered card is denied after this long.
    static let askTimeout: TimeInterval = 60

    static func decide(confirmation: AgentForwarding.Confirmation, keyAsksEachTime: Bool,
                       allowedForSession: Bool) -> AgentDecision {
        // The key's own "Ask each time" outranks the host: Face ID for every signature.
        if keyAsksEachTime { return .systemPrompt }
        if confirmation == .allowWhileConnected || allowedForSession { return .allow }
        return .ask
    }
}

/// One key a session's forwarded agent offers.
struct AgentOfferedKey: Sendable {
    let keyID: UUID
    let name: String
    /// A Secure Enclave key made with "Ask each time".
    let asksEachTime: Bool
    let identity: SSHAgentIdentity
}

/// The Allow card's question.
struct AgentPrompt: Identifiable, Equatable {
    let id = UUID()
    let hostName: String
    let keyName: String
    let keyID: UUID
    /// The user the signature signs in as somewhere else, when the request says.
    let user: String?

    /// "box wants to sign with laptop key"
    var title: String { "\(hostName) wants to sign with \(keyName)" }

    var detail: String {
        let what = user.map { "to sign in as \($0) on another server" } ?? "for a program running there"
        return "A program on \(hostName) asks to use this key \(what). Allow only if you just started that."
    }
}

enum AgentAnswer: Equatable {
    case allow
    /// Allow this one and the rest from this key until the session ends.
    case allowForSession
    case deny
}

/// One signature asked for, made or not: the session's use log and its toasts.
struct AgentUse: Identifiable, Equatable {
    enum Outcome: Equatable {
        case signed
        case refused(String)
    }

    let id = UUID()
    let date: Date
    let keyName: String
    let outcome: Outcome

    /// "Signed with laptop key", "Didn't sign with laptop key: Denied".
    var text: String {
        switch outcome {
        case .signed: return "Signed with \(keyName)"
        case .refused(let why): return "Didn't sign with \(keyName): \(why)"
        }
    }

    var signed: Bool { outcome == .signed }
}

/// A line shown briefly over the session.
struct AgentToast: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isWarning: Bool

    /// What uses made while the session was off screen add up to, shown on return.
    static func away(_ uses: [AgentUse]) -> AgentToast? {
        guard let last = uses.last else { return nil }
        if uses.count == 1 { return AgentToast(text: last.text + " while you were away", isWarning: !last.signed) }
        let signed = uses.filter(\.signed).count
        let keys = Set(uses.map(\.keyName))
        let what = keys.count == 1 ? "with \(keys.first!)" : "with \(keys.count) keys"
        let refused = uses.count - signed
        var text = signed == 0 ? "\(refused) signatures refused while you were away"
                               : "Signed \(signed) \(signed == 1 ? "time" : "times") \(what) while you were away"
        if signed > 0 && refused > 0 { text += ", \(refused) refused" }
        return AgentToast(text: text, isWarning: refused > 0)
    }
}

/// One session's forwarded agent: the card's questions, the indicator's state, toasts and
/// the use log. Lives with the `SessionController`; each connection starts it afresh
/// (`forwarding(...)`), so "Allow for this session" never outlives the connection.
@MainActor
final class AgentSession: ObservableObject {
    /// The question on the card (the first of any waiting).
    @Published private(set) var prompt: AgentPrompt?
    /// Whether this session forwards an agent right now (the Sessions menu's glyph).
    @Published private(set) var status: SSHAgentForwardingStatus = .off
    @Published private(set) var toast: AgentToast?
    /// Every signature asked for in this session, oldest first (at most `logLimit`).
    @Published private(set) var log: [AgentUse] = []

    static let logLimit = 100
    var askTimeout: TimeInterval = AgentPolicy.askTimeout
    var toastDuration: TimeInterval = 2.6
    var now: () -> Date = Date.init

    private struct Waiting {
        let prompt: AgentPrompt
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var waiting: [Waiting] = []
    private var keys: [String: AgentOfferedKey] = [:]  // by public key fingerprint
    private var confirmation: AgentForwarding.Confirmation = .ask
    private var allowedForSession: Set<UUID> = []
    private var hostName = ""
    private var generation = 0
    private var isOnScreen = true
    private var unseen: [AgentUse] = []
    /// Keys whose card went unanswered: the refusal that follows says so, not "denied".
    private var timedOut: Set<UUID> = []
    private var toastClear: Task<Void, Never>?

    var isForwarding: Bool { status == .active }

    /// The forwarding for a new connection to `hostName`, offering `keys`. Starts afresh:
    /// whatever was allowed for the last connection isn't any more.
    func forwarding(hostName: String, keys offered: [AgentOfferedKey],
                    confirmation: AgentForwarding.Confirmation) -> SSHAgentForwarding {
        connectionEnded()
        generation += 1
        let generation = self.generation
        self.hostName = hostName
        self.confirmation = confirmation
        keys = Dictionary(offered.map { ($0.identity.fingerprint, $0) }, uniquingKeysWith: { first, _ in first })
        return SSHAgentForwarding(
            identities: offered.map(\.identity),
            signTimeout: askTimeout + 30,
            authorize: { [weak self] request in
                guard let self else { return false }
                return await self.authorize(request, generation: generation)
            },
            onEvent: { [weak self] event in
                Task { @MainActor in self?.handle(event, generation: generation) }
            })
    }

    /// The decision for one request (the card, if it has to ask).
    func authorize(_ request: SSHAgentSignRequest, generation: Int) async -> Bool {
        guard generation == self.generation, let key = keys[request.identity.fingerprint] else { return false }
        switch AgentPolicy.decide(confirmation: confirmation, keyAsksEachTime: key.asksEachTime,
                                  allowedForSession: allowedForSession.contains(key.keyID)) {
        case .allow, .systemPrompt:
            return true
        case .ask:
            return await ask(AgentPrompt(hostName: hostName, keyName: key.name, keyID: key.keyID, user: request.userAuthUser))
        }
    }

    private func ask(_ prompt: AgentPrompt) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting.append(Waiting(prompt: prompt, continuation: continuation))
                if self.prompt == nil { self.prompt = prompt }
                // Strong captures: a waiting continuation must always be resumed (the
                // agent's task waits for it), even if the session is let go meanwhile.
                let timeout = askTimeout
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if self.waiting.contains(where: { $0.prompt.id == prompt.id }) { self.timedOut.insert(prompt.keyID) }
                    self.resolve(prompt.id, allowed: false)
                }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(prompt.id, allowed: false) }
        }
    }

    /// The user's answer to the card on screen.
    func answer(_ answer: AgentAnswer) {
        guard let prompt else { return }
        switch answer {
        case .deny:
            resolve(prompt.id, allowed: false)
        case .allow:
            resolve(prompt.id, allowed: true)
        case .allowForSession:
            allowedForSession.insert(prompt.keyID)
            resolve(prompt.id, allowed: true)
            // Others already waiting for the same key go through too.
            for other in waiting where other.prompt.keyID == prompt.keyID { resolve(other.prompt.id, allowed: true) }
        }
    }

    private func resolve(_ id: UUID, allowed: Bool) {
        guard let index = waiting.firstIndex(where: { $0.prompt.id == id }) else { return }
        let done = waiting.remove(at: index)
        done.continuation.resume(returning: allowed)
        if prompt?.id == id { prompt = waiting.first?.prompt }
    }

    func handle(_ event: SSHAgentEvent, generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .started:
            status = .active
        case .refusedByServer(let message):
            status = .refused(message)
            show(AgentToast(text: "Agent forwarding is off on this server", isWarning: true))
        case .listed:
            break
        case .signed(let comment, let fingerprint):
            record(AgentUse(date: now(), keyName: keys[fingerprint]?.name ?? comment, outcome: .signed))
        case .refused(let comment, let fingerprint, let reason):
            var reason = reason
            if reason == .denied, let key = keys[fingerprint], timedOut.remove(key.keyID) != nil { reason = .timedOut }
            record(AgentUse(date: now(), keyName: keys[fingerprint]?.name ?? comment, outcome: .refused(Self.words(reason))))
        }
    }

    static func words(_ reason: SSHAgentRefusal) -> String {
        switch reason {
        case .denied: return "denied"
        case .timedOut: return "no answer in time"
        case .sha1Refused: return "the server wanted an SHA-1 RSA signature"
        case .keyUnavailable(let why): return why
        case .signingFailed(let why): return why
        }
    }

    private func record(_ use: AgentUse) {
        log.append(use)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
        if isOnScreen {
            show(AgentToast(text: use.text, isWarning: !use.signed))
        } else {
            unseen.append(use)
        }
    }

    private func show(_ toast: AgentToast) {
        self.toast = toast
        toastClear?.cancel()
        let duration = toastDuration
        toastClear = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, self?.toast?.id == toast.id else { return }
            self?.toast = nil
        }
    }

    /// The session went on or off screen. Uses made while away are summed up on return.
    func setOnScreen(_ onScreen: Bool) {
        isOnScreen = onScreen
        guard onScreen, let summary = AgentToast.away(unseen) else { return }
        unseen.removeAll()
        show(summary)
    }

    /// The connection is gone: nothing forwards, questions still waiting are denied, and
    /// a later connection starts with nothing allowed.
    func connectionEnded() {
        status = .off
        allowedForSession.removeAll()
        for item in waiting { item.continuation.resume(returning: false) }
        waiting.removeAll()
        prompt = nil
    }

    #if DEBUG
    /// Screenshots on the demo transport: a session that forwards, with a question up.
    func showDemo(hostName: String, keyName: String, question: Bool) {
        status = .active
        self.hostName = hostName
        if question {
            prompt = AgentPrompt(hostName: hostName, keyName: keyName, keyID: UUID(), user: "git")
        }
    }
    #endif
}
