import Foundation

/// A host's SSH agent forwarding setting (OpenSSH's `ForwardAgent`, `ssh -A`): while an SSH
/// session to the host is up, programs on it (`git pull`, `ssh otherbox`) can ask this
/// device to sign with the offered keys. The keys never leave the device; the server only
/// gets signatures. Root on that server can ask too, for as long as the session lasts,
/// which is why it is off unless turned on for a host, and asks before each use by default.
///
/// Only over SSH sessions to the host itself: never on its jump hosts, never for Files,
/// and not over mosh (no SSH connection stays open).
public struct AgentForwarding: Equatable, Hashable, Sendable, Codable {
    public enum Confirmation: String, Equatable, Hashable, Sendable, Codable, CaseIterable {
        /// Every signature waits for Allow (or Face ID, for a key that asks each time).
        case ask
        /// Signs without asking while the session is connected (each use is still shown).
        case allowWhileConnected
    }

    public var isEnabled: Bool
    /// Keys offered besides the one the host signs in with, by stored key id, in order.
    public var extraKeyIDs: [UUID]
    public var confirmation: Confirmation

    public init(isEnabled: Bool = false, extraKeyIDs: [UUID] = [], confirmation: Confirmation = .ask) {
        self.isEnabled = isEnabled
        self.extraKeyIDs = extraKeyIDs
        self.confirmation = confirmation
    }

    /// Off, nothing extra, ask: a host that never had it (and encodes without it).
    public static let off = AgentForwarding()

    /// The keys offered, in order: the one the host signs in with (when it signs in with
    /// a key), then the extras, each once. Empty when forwarding is off.
    public func offeredKeyIDs(signInKey: UUID?) -> [UUID] {
        guard isEnabled else { return [] }
        var seen = Set<UUID>()
        return ([signInKey].compactMap { $0 } + extraKeyIDs).filter { seen.insert($0).inserted }
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, extraKeyIDs, confirmation
    }

    // Lenient: a confirmation this build doesn't know (from a newer one) reads as `.ask`,
    // the safer choice, rather than failing the whole host.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        extraKeyIDs = (try? c.decodeIfPresent([UUID].self, forKey: .extraKeyIDs)) ?? []
        confirmation = (try? c.decodeIfPresent(Confirmation.self, forKey: .confirmation)) ?? .ask
    }
}
