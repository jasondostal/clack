import ClackTransport
import Foundation

// From a parsed ssh_config to the hosts an import would create or update. Pure (the
// saved hosts and keys come in as values) so every rule is unit-tested; the panel
// (SSHConfigImportView) only shows a plan and collects the person's choices.
//
// - Every name a Host line gives without wildcards is offered as a host (wildcard-only
//   entries just give defaults). Names that end up at the same place (hostname, port,
//   user, jump host) are one host, the first name winning.
// - ProxyJump (and the classic `ProxyCommand ssh -W %h:%p host`) becomes Connect
//   through. A chain `a,b` is a then b. A jump host the config defines is that host; one
//   it doesn't is created with just its address. Loops are broken (with a note) and
//   never followed twice. Jump hosts come before the hosts that use them.
// - A host the same as a saved one (same hostname, port and user) is a duplicate:
//   skipped unless the person picks update or add anyway. A skipped duplicate still
//   serves as the jump host for imported hosts that go through it.
// - IdentityFile can't be read from here: the file's name is matched against the
//   names of keys already in Clack; otherwise the host signs in with a password until
//   a key is picked in the editor (the preview says so).

/// What a host that is already saved does on import.
enum SSHImportDuplicateChoice: String, CaseIterable, Hashable {
    /// Keep the saved host as it is (the default).
    case skip
    /// Take the config's address, jump host, forwards, startup command and key into it.
    case update
    /// Save the imported one as well.
    case addAnyway
}

/// How an imported host will sign in.
enum SSHImportCredential: Equatable {
    /// No IdentityFile: a password, asked for when connecting.
    case password
    /// An IdentityFile whose name matches a key in Clack.
    case key(name: String)
    /// An IdentityFile Clack has no key for: choose one in the editor (password until then).
    case keyNotFound(file: String)
}

/// One host the import offers.
struct SSHImportEntry: Identifiable, Equatable {
    /// The id it gets if it is created.
    let id: UUID
    var name: String
    /// Other names in the config that lead to the same place.
    var otherAliases: [String] = []
    /// The Host line that first names it; nil for a jump host the config doesn't define.
    var line: Int?
    var hostname: String
    var port: Int
    /// nil: the config doesn't say (the panel asks for one user for all of these).
    var user: String?
    /// The entry it connects through.
    var upstream: UUID?
    /// The config says how to reach it (ProxyJump, ProxyCommand, or `none`): an update
    /// takes that; otherwise an update keeps the saved host's jump host.
    var setsJump = false
    var forwards: [PortForward] = []
    var startupCommand: String?
    var keyID: UUID?
    var credential: SSHImportCredential = .password
    /// What the config says for it that isn't imported, in words.
    var notes: [String] = []
    /// ForwardAgent as the config has it (nil = not said). See `SSHConfigImporter.applyForwardAgent`.
    var forwardAgent: Bool?

    /// Named by a Host line (false: a jump host only mentioned in ProxyJump).
    var isDefined: Bool { line != nil }
}

/// The choices on the preview.
struct SSHImportChoices: Equatable {
    /// Hosts switched off (a jump host another included host needs stays in regardless).
    var excluded: Set<UUID> = []
    /// For duplicates; missing = skip.
    var duplicates: [UUID: SSHImportDuplicateChoice] = [:]
    /// Created hosts use mosh (the config can't say).
    var useMosh = false
    /// Created hosts go in this group; nil = ungrouped.
    var group: String?
    /// User for hosts whose config names none.
    var defaultUser = ""
    /// Key for created hosts whose config names none Clack has (no IdentityFile, or one
    /// that isn't in Clack); nil = they sign in with a password, asked when connecting.
    var defaultKeyID: UUID?
}

/// What importing would do to the saved hosts.
struct SSHImportChanges: Equatable {
    /// New hosts, jump hosts first, in the order they are listed.
    var created: [HostProfile] = []
    /// Saved hosts with the config's values taken in.
    var updated: [HostProfile] = []
    /// Hosts whose jump host would have made a loop with saved hosts: they connect directly.
    var loopsBroken: [String] = []

    var isEmpty: Bool { created.isEmpty && updated.isEmpty }
}

struct SSHImportPlan {
    /// Jump hosts before the hosts that use them.
    var entries: [SSHImportEntry] = []
    /// The config's problems and skipped lines, then the importer's own (loops), by line.
    var notes: [SSHConfigNote] = []
    var ignored: [(keyword: String, lines: [Int])] = []
    /// Defined hosts past `SSHConfigImporter.limit`, left out.
    var omitted = 0
    var tooLarge = false
    /// The hosts saved when the plan was made (duplicates are judged against them).
    var existing: [HostProfile] = []

    func entry(_ id: UUID) -> SSHImportEntry? { entries.first { $0.id == id } }

    func user(for entry: SSHImportEntry, _ choices: SSHImportChoices) -> String? {
        if let user = entry.user, !user.isEmpty { return user }
        let fallback = choices.defaultUser.trimmingCharacters(in: .whitespaces)
        return fallback.isEmpty || fallback.contains(where: \.isWhitespace) ? nil : fallback
    }

    /// The saved host this one is the same as: same hostname (without case), port and
    /// user, and then
    /// - the saved host with this entry's name, when there is one (several saved hosts
    ///   can share an address: `box` and `box-tunnel`); otherwise
    /// - nothing, when the config has other names for the same address: those are
    ///   different ways in, and only a host saved under the same name is "the same"
    ///   (else every one of them would be taken for, and update, the first saved host);
    /// - the first saved host at that address, when this is the config's only name for it
    ///   (a host renamed in Clack is still that host).
    func duplicate(of entry: SSHImportEntry, _ choices: SSHImportChoices) -> HostProfile? {
        guard let user = user(for: entry, choices) else { return nil }
        func sameAddress(_ hostname: String, _ port: Int, _ username: String?) -> Bool {
            hostname.caseInsensitiveCompare(entry.hostname) == .orderedSame && port == entry.port && username == user
        }
        let saved = existing.filter { sameAddress($0.hostname, $0.port, $0.username) }
        guard !saved.isEmpty else { return nil }
        let names = ([entry.name] + entry.otherAliases).map { $0.lowercased() }
        if let named = saved.first(where: { names.contains($0.displayName.lowercased()) }) { return named }
        let hasSibling = entries.contains {
            $0.id != entry.id && sameAddress($0.hostname, $0.port, self.user(for: $0, choices))
        }
        return hasSibling ? nil : saved.first
    }

    func duplicateChoice(for entry: SSHImportEntry, _ choices: SSHImportChoices) -> SSHImportDuplicateChoice? {
        duplicate(of: entry, choices) == nil ? nil : choices.duplicates[entry.id] ?? .skip
    }

    /// For each entry another included host goes through, the hosts that need it.
    func neededBy(_ choices: SSHImportChoices) -> [UUID: [UUID]] {
        var needed: [UUID: [UUID]] = [:]
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for entry in entries where !choices.excluded.contains(entry.id) {
            var next = entry.upstream
            var steps = 0
            while let id = next, let hop = byID[id], steps <= entries.count {
                needed[id, default: []].append(entry.id)
                // A skipped duplicate is the saved host, as it is: its own jump host is its business.
                if duplicateChoice(for: hop, choices) == .skip { break }
                next = hop.upstream
                steps += 1
            }
        }
        return needed
    }

    func isIncluded(_ entry: SSHImportEntry, _ choices: SSHImportChoices, neededBy: [UUID: [UUID]]? = nil) -> Bool {
        !choices.excluded.contains(entry.id) || !((neededBy ?? self.neededBy(choices))[entry.id] ?? []).isEmpty
    }

    /// Included hosts that have no user yet (the import waits for one).
    func missingUsers(_ choices: SSHImportChoices) -> [SSHImportEntry] {
        let needed = neededBy(choices)
        return entries.filter { isIncluded($0, choices, neededBy: needed) && user(for: $0, choices) == nil }
    }

    /// Defined hosts (the ones a person would count), and how many are included.
    func counts(_ choices: SSHImportChoices) -> (included: Int, total: Int) {
        let needed = neededBy(choices)
        return (entries.filter { isIncluded($0, choices, neededBy: needed) }.count, entries.count)
    }

    /// What the store gets. Hosts without a user are left out (the panel doesn't
    /// import until every included host has one).
    func changes(_ choices: SSHImportChoices) -> SSHImportChanges {
        let needed = neededBy(choices)
        var refs: [UUID: UUID] = [:]
        var changes = SSHImportChanges()
        var updatedByID: [UUID: HostProfile] = [:]
        var updateOrder: [UUID] = []
        for entry in entries where isIncluded(entry, choices, neededBy: needed) {
            guard let user = user(for: entry, choices) else { continue }
            let jump = entry.upstream.flatMap { refs[$0] }
            if let saved = duplicate(of: entry, choices) {
                switch duplicateChoice(for: entry, choices) ?? .skip {
                case .skip:
                    refs[entry.id] = saved.id
                    continue
                case .update:
                    refs[entry.id] = saved.id
                    var host = updatedByID[saved.id] ?? saved
                    host.hostname = entry.hostname
                    host.port = entry.port
                    host.username = user
                    if entry.setsJump { host.jumpHostID = jump == saved.id ? nil : jump }
                    // The same rules again keep the saved ones (their ids and labels).
                    let rule: (PortForward) -> String = { "\($0.kind.rawValue):\($0.localPort):\($0.destinationHost.lowercased()):\($0.destinationPort)" }
                    if !entry.forwards.isEmpty, entry.forwards.map(rule) != host.forwards.map(rule) { host.forwards = entry.forwards }
                    if let command = entry.startupCommand { host.startupCommand = command }
                    if let keyID = entry.keyID { host.auth = .key(id: keyID) }
                    if let agent = entry.forwardAgent { _ = SSHConfigImporter.applyForwardAgent(agent, to: &host) }
                    if updatedByID[saved.id] == nil { updateOrder.append(saved.id) }
                    updatedByID[saved.id] = host
                    continue
                case .addAnyway:
                    break
                }
            }
            refs[entry.id] = entry.id
            var host = HostProfile(id: entry.id, name: entry.name, hostname: entry.hostname, port: entry.port,
                                   username: user, auth: (entry.keyID ?? choices.defaultKeyID).map { .key(id: $0) } ?? .password,
                                   startupCommand: entry.startupCommand, carrier: choices.useMosh ? .mosh : .ssh,
                                   jumpHostID: jump, forwards: entry.forwards, group: choices.group)
            if let agent = entry.forwardAgent { _ = SSHConfigImporter.applyForwardAgent(agent, to: &host) }
            changes.created.append(host)
        }
        changes.updated = updateOrder.compactMap { id in
            updatedByID[id].flatMap { host in existing.first { $0.id == id } == host ? nil : host }
        }
        changes.loopsBroken = Self.breakLoops(&changes, existing: existing)
        return changes
    }

    /// An update can point a saved host at a jump host whose own chain comes back to
    /// it. Such a host connects directly instead. Returns their names.
    private static func breakLoops(_ changes: inout SSHImportChanges, existing: [HostProfile]) -> [String] {
        var broken: [String] = []
        for _ in 0..<(changes.created.count + changes.updated.count + 1) {
            var all = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for host in changes.updated + changes.created { all[host.id] = host }
            let lookup: (UUID) -> HostProfile? = { all[$0] }
            var fixed = false
            for index in changes.updated.indices {
                if isLoop({ try JumpRoute.resolve(changes.updated[index], lookup: lookup) }) {
                    broken.append(changes.updated[index].displayName)
                    changes.updated[index].jumpHostID = nil
                    fixed = true
                    break
                }
            }
            if !fixed { break }
        }
        return broken
    }
}

private func isLoop(_ resolve: () throws -> [HostProfile]) -> Bool {
    do {
        _ = try resolve()
        return false
    } catch JumpRoute.Failure.loop {
        return true
    } catch {
        return false
    }
}

enum SSHConfigImporter {
    /// Hosts offered from one config at most; the rest are counted, not listed.
    static let limit = 500

    static func plan(_ text: String, existing: [HostProfile], keys: [StoredKeyInfo], limit: Int = limit) -> SSHImportPlan {
        let file = SSHConfigParser.parse(text)
        var builder = Builder(file: file, keys: keys)
        let aliases = file.definedAliases
        for (alias, _) in aliases.prefix(limit) {
            _ = builder.node(alias: alias, user: nil, port: nil, upstream: .config, stack: [])
        }
        var plan = SSHImportPlan(entries: builder.entries, ignored: file.ignored,
                                 omitted: max(0, aliases.count - limit), tooLarge: file.tooLarge, existing: existing)
        plan.notes = (file.notes + builder.notes).sorted { $0.line < $1.line }
        return plan
    }

    /// ForwardAgent is deliberately NOT carried over, although the host has a field for
    /// it (`HostProfile.agentForwarding`): agent forwarding lets the server use the
    /// phone's keys, so in Clack it is switched on per host, by hand, in the editor. A
    /// pasted config (often `Host *` / `ForwardAgent yes`) must not turn it on for a
    /// batch of hosts. Returns whether it was carried over; the preview lists it as not
    /// imported.
    static func applyForwardAgent(_ value: Bool, to host: inout HostProfile) -> Bool {
        false
    }

    /// A key name and a file name compared without case, separators and the usual
    /// extensions: "id_ed25519" matches a key named "id ed25519" or "ID-ED25519.pem".
    static func keyMatchName(_ text: String) -> String {
        var name = (text as NSString).lastPathComponent.lowercased()
        for suffix in [".pem", ".key", ".pub", ".openssh"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return String(name.filter { !" _-.".contains($0) })
    }

    // MARK: Building

    private struct Builder {
        let file: SSHConfigFile
        let keys: [StoredKeyInfo]
        var entries: [SSHImportEntry] = []
        var notes: [SSHConfigNote] = []
        private var byKey: [String: Int] = [:]
        /// Alias (lowercased) reached as ssh would for `ssh alias` -> its entry.
        private var byAlias: [String: Int] = [:]
        /// Entries named "x via y" as a later hop of a chain (renamed if ssh x reaches them too).
        private var chainNamed: Set<Int> = []
        private let definedLines: [String: Int]

        init(file: SSHConfigFile, keys: [StoredKeyInfo]) {
            self.file = file
            self.keys = keys
            definedLines = Dictionary(file.definedAliases.map { ($0.alias.lowercased(), $0.line) },
                                      uniquingKeysWith: { a, _ in a })
        }

        enum Upstream {
            /// As the config says for this name.
            case config
            /// A later hop of a chain: through the previous hop (nil = direct).
            case explicit(Int?)
        }

        /// The entry for reaching `alias` (with a hop's own user and port), made if new.
        mutating func node(alias: String, user userOverride: String?, port portOverride: Int?,
                           upstream: Upstream, stack: [String]) -> Int {
            let aliasKey = alias.lowercased()
            let plain = userOverride == nil && portOverride == nil
            if plain, case .config = upstream, let known = byAlias[aliasKey] {
                return known
            }
            let resolved = file.resolve(alias)
            var hostNotes: [String] = []
            var upstreamIndex: Int?
            var setsJump = false
            switch upstream {
            case .explicit(let index):
                upstreamIndex = index
                setsJump = true
            case .config:
                let next = stack + [aliasKey]
                switch resolved.proxy {
                case .proxyJump(let hops)?:
                    setsJump = true
                    upstreamIndex = chain(hops, stack: next, line: resolved.proxyLine ?? 0, for: alias)
                case .proxyCommand(nil, _)?:
                    setsJump = true
                case .proxyCommand(_, let hop?)?:
                    setsJump = true
                    upstreamIndex = chain([hop], stack: next, line: resolved.proxyLine ?? 0, for: alias)
                case .proxyCommand(_?, nil)?:
                    hostNotes.append("ProxyCommand (line \(resolved.proxyLine ?? 0)) not imported: Clack can't run a command on this device. If it reached the host through another, pick that under Connect through.")
                default:
                    break
                }
            }

            let hostname = resolved.hostName.flatMap { $0.isEmpty ? nil : $0 } ?? alias
            let user = userOverride ?? resolved.user
            let port = portOverride ?? resolved.port ?? 22
            let upstreamID = upstreamIndex.map { entries[$0].id }
            // Two names for one box are one host only when they also connect the same way:
            // `Host db` and `Host db-tunnel` with a LocalForward are two hosts in Clack.
            var unused: [String] = []
            let rules = forwards(resolved, notes: &unused)
                .map { "\($0.kind.rawValue):\($0.localPort):\($0.destinationHost.lowercased()):\($0.destinationPort)" }
                .joined(separator: ",")
            let command: String = { if case .some(.some(let text)) = resolved.remoteCommand { return text } else { return "" } }()
            let key = [hostname.lowercased(), String(port), user ?? "", upstreamID?.uuidString ?? "-", rules, command]
                .joined(separator: "\u{1}")
            if let index = byKey[key] {
                if plain, case .config = upstream, chainNamed.contains(index) {
                    chainNamed.remove(index)
                    entries[index].name = alias
                } else if definedLines[aliasKey] != nil, entries[index].name.lowercased() != aliasKey,
                   !entries[index].otherAliases.contains(where: { $0.lowercased() == aliasKey }) {
                    if entries[index].line == nil {
                        entries[index].otherAliases.append(entries[index].name)
                        entries[index].name = alias
                        entries[index].line = definedLines[aliasKey]
                    } else {
                        entries[index].otherAliases.append(alias)
                    }
                }
                if plain, case .config = upstream { byAlias[aliasKey] = index }
                return index
            }

            var entry = SSHImportEntry(id: UUID(), name: alias, line: definedLines[aliasKey], hostname: hostname,
                                       port: port, user: user, upstream: upstreamID, setsJump: setsJump)
            entry.forwards = forwards(resolved, notes: &hostNotes)
            for line in resolved.remoteForwardLines {
                hostNotes.append("RemoteForward (line \(line)) not imported: Clack doesn't forward from the server back to this device.")
            }
            if case .some(let command) = resolved.remoteCommand { entry.startupCommand = command }
            if let tty = resolved.requestTTY, ["no", "false"].contains(tty) {
                hostNotes.append("RequestTTY \(tty) not imported: Clack always opens a terminal.")
            }
            if let agent = resolved.forwardAgent {
                entry.forwardAgent = agent
                var scratch = HostProfile(name: "", hostname: "", username: "", auth: .password)
                if agent, !SSHConfigImporter.applyForwardAgent(agent, to: &scratch) {
                    hostNotes.append("ForwardAgent yes not imported: Clack doesn't forward an agent from here yet.")
                }
            }
            (entry.keyID, entry.credential) = credential(resolved.identityFiles)
            if case .keyNotFound(let file) = entry.credential {
                hostNotes.append("IdentityFile \(file): no key by that name in Clack. Import it in Keys, then pick it in the editor; until then it asks for a password.")
            }
            entry.notes = hostNotes
            var name = alias
            if case .explicit(let previous?) = upstream { name = "\(alias) via \(entries[previous].name)" }
            entry.name = uniqueName(name, user: userOverride)
            entries.append(entry)
            let index = entries.count - 1
            if case .explicit(_?) = upstream { chainNamed.insert(index) }
            byKey[key] = index
            if plain, case .config = upstream { byAlias[aliasKey] = index }
            return index
        }

        /// `a,b,c` as entries, each through the one before: returns the last.
        private mutating func chain(_ hops: [SSHJumpHop], stack: [String], line: Int, for alias: String) -> Int? {
            var previous: Int?
            for (position, hop) in hops.enumerated() {
                if stack.contains(hop.host.lowercased()) {
                    let loop = (stack + [hop.host.lowercased()]).joined(separator: " \u{2192} ")
                    let reached = previous.map { "through " + entries[$0].name } ?? "directly"
                    notes.append(SSHConfigNote(kind: .problem, line: line,
                                               message: "ProxyJump goes round in a loop (\(loop)): \(alias) is imported connecting \(reached)."))
                    return previous
                }
                previous = node(alias: hop.host, user: hop.user, port: hop.port,
                                upstream: position == 0 ? .config : .explicit(previous), stack: stack)
            }
            return previous
        }

        private func forwards(_ resolved: SSHResolvedHost, notes: inout [String]) -> [PortForward] {
            var rules: [PortForward] = []
            for option in resolved.localForwards + resolved.dynamicForwards {
                let spec: SSHForwardSpec
                let kind: PortForward.Kind
                switch option.value {
                case .localForward(let value): spec = value; kind = .local
                case .dynamicForward(let value): spec = value; kind = .dynamic
                default: continue
                }
                let name = kind == .local ? "LocalForward" : "DynamicForward"
                guard !rules.contains(where: { $0.localPort == spec.listenPort }) else {
                    notes.append("\(name) (line \(option.line)) skipped: port \(spec.listenPort) is already forwarded.")
                    continue
                }
                guard rules.count < ForwardRuleInput.maxRules else {
                    notes.append("\(name) (line \(option.line)) skipped: a host has at most \(ForwardRuleInput.maxRules) forwards.")
                    continue
                }
                if spec.bindsBeyondLoopback {
                    notes.append("\(name) (line \(option.line)) listens on this device only, not on \(spec.bindAddress ?? ""): Clack's forwards are loopback only.")
                }
                rules.append(kind == .local
                             ? PortForward(kind: .local, localPort: spec.listenPort, destinationHost: spec.destinationHost,
                                           destinationPort: spec.destinationPort)
                             : PortForward(kind: .dynamic, localPort: spec.listenPort))
            }
            return rules
        }

        private func credential(_ files: [String]) -> (UUID?, SSHImportCredential) {
            guard !files.isEmpty else { return (nil, .password) }
            for file in files {
                let wanted = SSHConfigImporter.keyMatchName(file)
                guard !wanted.isEmpty else { continue }
                if let key = keys.first(where: { SSHConfigImporter.keyMatchName($0.name) == wanted }) {
                    return (key.id, .key(name: key.name))
                }
            }
            return (nil, .keyNotFound(file: (files[0] as NSString).lastPathComponent))
        }

        /// The alias, or (for a second entry with the same name) user@alias, then "alias 2"…
        private func uniqueName(_ alias: String, user: String?) -> String {
            let taken = Set(entries.map { $0.name.lowercased() })
            if !taken.contains(alias.lowercased()) { return alias }
            if let user, !taken.contains("\(user)@\(alias)".lowercased()) { return "\(user)@\(alias)" }
            var n = 2
            while taken.contains("\(alias) \(n)".lowercased()) { n += 1 }
            return "\(alias) \(n)"
        }
    }
}
