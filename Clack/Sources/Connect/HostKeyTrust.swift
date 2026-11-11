import Foundation
import ClackTransport

/// One trust question for the user.
struct HostKeyRequest: Identifiable, Equatable {
    let id = UUID()
    /// "hostname" or "hostname:port", as shown to the user.
    let endpoint: String
    let presented: HostKey
    /// Non-nil when the key CHANGED since we last trusted this host.
    let previous: HostKey?
    /// Where this host sits on the way through jump hosts ("Jump host on the way to
    /// db", "Reached through bastion"); nil for a direct connection.
    var route: String? = nil

    var isChange: Bool { previous != nil }
}

/// Presents host key questions to the UI and waits for the answer.
@MainActor
final class HostKeyPrompter: ObservableObject {
    @Published private(set) var request: HostKeyRequest?
    private var pending: CheckedContinuation<Bool, Never>?

    func ask(_ request: HostKeyRequest) async -> Bool {
        // Only one question at a time; a newer one cancels (declines) the older.
        answer(false)
        return await withCheckedContinuation { continuation in
            pending = continuation
            self.request = request
        }
    }

    func answer(_ trust: Bool) {
        let continuation = pending
        pending = nil
        request = nil
        continuation?.resume(returning: trust)
    }
}

/// The trust-on-first-use policy, independent of any transport.
enum HostKeyTrust {
    /// - Same key as stored: proceed silently.
    /// - New host: ask; on yes, remember the key.
    /// - Changed key: ask with the warning; on yes (explicit), replace the stored key.
    static func validate(
        presented: HostKey,
        known: HostKey?,
        endpoint: String,
        route: String? = nil,
        ask: (HostKeyRequest) async -> Bool,
        remember: (HostKey) -> Void
    ) async -> Bool {
        switch HostKeyDecision.decide(presented: presented, known: known) {
        case .trusted:
            return true
        case .unknown:
            let trust = await ask(HostKeyRequest(endpoint: endpoint, presented: presented, previous: nil, route: route))
            if trust { remember(presented) }
            return trust
        case .changed(let previous):
            let trust = await ask(HostKeyRequest(endpoint: endpoint, presented: presented, previous: previous, route: route))
            if trust { remember(presented) }
            return trust
        }
    }

    static func endpoint(hostname: String, port: Int) -> String {
        if port == 22 { return hostname }
        // An IPv6 literal needs brackets before a port.
        return hostname.contains(":") ? "[\(hostname)]:\(port)" : "\(hostname):\(port)"
    }

    static func endpoint(hostname: String, port: Int, username: String) -> String {
        "\(username)@" + endpoint(hostname: hostname, port: port)
    }
}
