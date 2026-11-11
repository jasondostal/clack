import ClackTransport
import Foundation

/// The hosts screen's sections: ungrouped hosts first (no header, so a list without
/// groups looks as it always has), then one section per group, groups by name. Within
/// a section hosts keep the list's own (manual) order. Pure, for tests.
enum HostSections {
    struct Section: Identifiable, Equatable {
        /// nil: the ungrouped hosts.
        var group: String?
        var hosts: [HostProfile]
        var id: String { group.map { "group:" + $0 } ?? "ungrouped" }
    }

    static func sections(_ hosts: [HostProfile]) -> [Section] {
        var ungrouped: [HostProfile] = []
        var grouped: [String: [HostProfile]] = [:]
        for host in hosts {
            if let group = host.group { grouped[group, default: []].append(host) } else { ungrouped.append(host) }
        }
        var sections: [Section] = ungrouped.isEmpty ? [] : [Section(group: nil, hosts: ungrouped)]
        for name in sortedNames(grouped.keys) {
            sections.append(Section(group: name, hosts: grouped[name]!))
        }
        return sections
    }

    /// The groups in use, by name.
    static func groupNames(_ hosts: [HostProfile]) -> [String] {
        sortedNames(Set(hosts.compactMap(\.group)))
    }

    /// Group names in the hosts screen's order.
    static func sortedNames<S: Sequence>(_ names: S) -> [String] where S.Element == String {
        names.sorted { a, b in
            let order = a.localizedStandardCompare(b)
            return order == .orderedSame ? a < b : order == .orderedAscending
        }
    }

    /// Longest group name kept.
    static let maxNameLength = 40

    /// A typed group name as stored: whitespace (and line breaks) collapsed and trimmed,
    /// cut to `maxNameLength`; nil when nothing is left. A name differing from an existing
    /// group only in case is that group.
    static func normalized(_ text: String, existing: [String] = []) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let joined = String(words.joined(separator: " ").prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
        guard !joined.isEmpty else { return nil }
        return existing.first { $0.caseInsensitiveCompare(joined) == .orderedSame } ?? joined
    }
}

/// Which group sections are collapsed, on this device only (never synced). Stored as
/// the names, one per line, in UserDefaults.
enum HostGroupCollapse {
    static let key = "hostGroupsCollapsed"

    static func decode(_ stored: String) -> Set<String> {
        Set(stored.split(separator: "\n").map(String.init))
    }

    static func encode(_ names: Set<String>) -> String {
        names.sorted().joined(separator: "\n")
    }
}

/// The hosts screen's search.
enum HostFilter {
    /// The search field shows once there are more hosts than this (as in the snippets panel).
    static let searchThreshold = 6

    /// Hosts matching `query`: every word (case and accent insensitive) somewhere in
    /// the name, hostname, user, group or jump host's name. Name matches first, then
    /// the rest, each in list order. An empty query is the whole list.
    static func filter(_ hosts: [HostProfile], query: String, jumpName: (HostProfile) -> String? = { _ in nil }) -> [HostProfile] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return hosts }
        func contains(_ text: String?, _ word: String) -> Bool {
            guard let text else { return false }
            return text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var byName: [HostProfile] = []
        var byOther: [HostProfile] = []
        for host in hosts {
            let jump = jumpName(host)
            let fields = [host.displayName, host.hostname, host.username, host.group, jump]
            guard words.allSatisfy({ word in fields.contains { contains($0, word) } }) else { continue }
            if words.allSatisfy({ contains(host.displayName, $0) }) { byName.append(host) } else { byOther.append(host) }
        }
        return byName + byOther
    }
}
