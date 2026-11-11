import Foundation

/// The hosts a connection to a host goes through (its jump host, that host's jump
/// host, ...), outermost first. Pure: the caller looks hosts up by id.
///
/// A chain stops at `maxHops` jump hosts, never visits a host twice, and every
/// reference must resolve. Each failure says which host it is about, in words a
/// person can act on.
public enum JumpRoute {
    /// Jump hosts allowed in front of one target (OpenSSH has no limit; four is more
    /// than any sane network and keeps a mistake from opening a long chain).
    public static let maxHops = 4

    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
        /// `host` names a jump host that isn't saved here (deleted, or not synced yet).
        case missing(host: String)
        /// Following the jump hosts comes back to a host already in the chain.
        case loop(names: [String])
        /// More than `maxHops` jump hosts.
        case tooLong(host: String, limit: Int)

        public var description: String {
            switch self {
            case .missing(let host):
                return "\(host) connects through a jump host that isn't on this device (deleted, or not synced here yet). Edit \(host) and choose another under Connect through, or None."
            case .loop(let names):
                return "The jump hosts go round in a loop (\(names.joined(separator: " \u{2192} "))). Edit one of them and change Connect through."
            case .tooLong(let host, let limit):
                return "\(host) is more than \(limit) jump hosts away. Clack goes through at most \(limit)."
            }
        }

        public var errorDescription: String? { description }
    }

    /// The jump hosts in front of `host`, outermost first ([] = direct).
    public static func resolve(_ host: HostProfile, lookup: (UUID) -> HostProfile?) throws -> [HostProfile] {
        var chain: [HostProfile] = []
        var seen: [UUID] = [host.id]
        var names = [host.displayName]
        var current = host
        while let nextID = current.jumpHostID {
            guard let next = lookup(nextID) else { throw Failure.missing(host: current.displayName) }
            names.append(next.displayName)
            if seen.contains(next.id) { throw Failure.loop(names: names) }
            guard chain.count < maxHops else { throw Failure.tooLong(host: host.displayName, limit: maxHops) }
            seen.append(next.id)
            chain.insert(next, at: 0)
            current = next
        }
        return chain
    }

    /// The hosts `host` may name as its jump host: every other host whose own chain
    /// does not come back through `host` (picking one of those would make a loop).
    /// Hosts whose chains are already broken stay pickable; connecting says why.
    public static func candidates(for host: HostProfile, among hosts: [HostProfile]) -> [HostProfile] {
        let byID = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return hosts.filter { candidate in
            guard candidate.id != host.id else { return false }
            var current: HostProfile? = candidate
            var steps = 0
            while let hop = current, steps <= maxHops + 1 {
                if hop.id == host.id { return false }
                current = hop.jumpHostID.flatMap { byID[$0] }
                steps += 1
            }
            return true
        }
    }
}
