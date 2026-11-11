import Foundation

// OpenSSH client configuration (ssh_config), read the way `ssh` reads it, for the
// "Import from SSH config" panel. Pure: text in, values out; no files, no UI.
//
// What is understood:
// - `Host` blocks with several patterns, `*` and `?` wildcards and `!negation`
//   (a block applies to a name when one plain pattern matches and no negated one does).
// - Options before the first `Host` apply to every host, like `Host *`.
// - First obtained value wins: the first block (top to bottom) that matches a host
//   and sets an option decides it, so `Host *` at the end gives defaults and at the
//   top overrides. IdentityFile, LocalForward, DynamicForward and RemoteForward add up.
// - Keywords in any case; `keyword value`, `keyword=value`, `keyword = value`; double
//   quotes around values with spaces; `#` comments (whole line, or a word starting with
//   `#`); tabs; CRLF line ends; a byte-order mark.
// - `Match` blocks are skipped (with a note; `exec` is never run) and `Include` can't be
//   followed from pasted text (a note says so).
// - Options Clack has no use for are listed once, by line, so nothing is lost silently.

/// Something about a line the person should know: it couldn't be read, or was skipped.
struct SSHConfigNote: Equatable, Hashable {
    enum Kind: Equatable, Hashable {
        /// The line couldn't be used (a bad value, a missing one, a stray quote).
        case problem
        /// Understood, but deliberately not followed (Match, Include).
        case skipped
    }

    var kind: Kind
    var line: Int
    var message: String

    /// "Line 7: Port must be a number from 1 to 65535."
    var text: String { "Line \(line): \(message)" }
}

/// One hop of a ProxyJump chain: `[user@]host[:port]` or `ssh://[user@]host[:port]`.
struct SSHJumpHop: Equatable, Hashable {
    var user: String?
    var host: String
    var port: Int?
}

/// A LocalForward or DynamicForward. For a dynamic forward the destination is empty.
struct SSHForwardSpec: Equatable, Hashable {
    /// The address to listen on, as written ("*", "0.0.0.0", "localhost"); nil = the default.
    var bindAddress: String?
    var listenPort: Int
    var destinationHost = ""
    var destinationPort = 0

    /// True when the config asks to listen somewhere other than this device's loopback.
    var bindsBeyondLoopback: Bool {
        guard let bind = bindAddress?.lowercased(), !bind.isEmpty else { return false }
        return !["localhost", "127.0.0.1", "::1"].contains(bind)
    }
}

/// A recognised option's value, checked when the line is read.
enum SSHConfigValue: Equatable {
    case hostName(String)
    case user(String)
    case port(Int)
    case identityFile(String)
    /// `ProxyJump none` is the empty chain.
    case proxyJump([SSHJumpHop])
    /// `ProxyCommand`: the command, and the hop when it is the classic `ssh -W %h:%p host`
    /// (Clack can go through that host as a jump host). nil command = `none`.
    case proxyCommand(String?, hop: SSHJumpHop?)
    case localForward(SSHForwardSpec)
    case dynamicForward(SSHForwardSpec)
    case remoteForward
    /// nil = `none`.
    case remoteCommand(String?)
    case requestTTY(String)
    case forwardAgent(Bool)
    /// Understood and deliberately ignored without a note (ServerAliveInterval).
    case silent
}

struct SSHConfigFile: Equatable {
    struct Pattern: Equatable {
        var text: String
        var negated: Bool
        var isWildcard: Bool { text.contains("*") || text.contains("?") }
    }

    struct Option: Equatable {
        var value: SSHConfigValue
        var line: Int
    }

    struct Block: Equatable {
        /// nil: the options before the first Host line (they apply to every host).
        var patterns: [Pattern]?
        var line: Int
        var options: [Option] = []
    }

    /// Host blocks in file order (Match blocks are left out).
    var blocks: [Block] = []
    /// Problems and skipped lines, in line order.
    var notes: [SSHConfigNote] = []
    /// Options Clack doesn't use, as first spelled, with the lines they are on.
    var ignored: [(keyword: String, lines: [Int])] = []
    /// The text was over `SSHConfigParser.maxBytes`: nothing was read.
    var tooLarge = false

    static func == (a: SSHConfigFile, b: SSHConfigFile) -> Bool {
        a.blocks == b.blocks && a.notes == b.notes && a.tooLarge == b.tooLarge
            && a.ignored.map(\.keyword) == b.ignored.map(\.keyword) && a.ignored.map(\.lines) == b.ignored.map(\.lines)
    }
}

enum SSHConfigParser {
    /// Bigger than any real config by a wide margin; past this nothing is read.
    static let maxBytes = 1_000_000

    static func parse(_ text: String) -> SSHConfigFile {
        var file = SSHConfigFile()
        guard text.utf8.count <= maxBytes else {
            file.tooLarge = true
            return file
        }
        var ignoredIndex: [String: Int] = [:]
        var current = SSHConfigFile.Block(patterns: nil, line: 0)
        /// Inside a Match block: its options are skipped until the next Host or Match.
        var inMatch = false

        func finishBlock() {
            if !inMatch, current.patterns != nil || !current.options.isEmpty { file.blocks.append(current) }
        }

        var lineNumber = 0
        // "\r\n" is one Character in Swift: split on it as well as on "\n" and a lone "\r".
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            lineNumber += 1
            var line = Substring(rawLine)
            if line.hasSuffix("\r") { line = line.dropLast() }
            if lineNumber == 1, line.hasPrefix("\u{FEFF}") { line = line.dropFirst() }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let (keyword, rest) = splitKeyword(trimmed)
            let lower = keyword.lowercased()
            func problem(_ message: String) {
                file.notes.append(SSHConfigNote(kind: .problem, line: lineNumber, message: message))
            }

            switch lower {
            case "host":
                finishBlock()
                inMatch = false
                guard let words = tokenize(rest) else { problem("A quote isn't closed."); current = .init(patterns: [], line: lineNumber); continue }
                if words.isEmpty { problem("Host needs at least one name or pattern.") }
                let patterns = words.map { word -> SSHConfigFile.Pattern in
                    word.hasPrefix("!") ? .init(text: String(word.dropFirst()), negated: true) : .init(text: word, negated: false)
                }
                current = SSHConfigFile.Block(patterns: patterns, line: lineNumber)
                continue
            case "match":
                finishBlock()
                inMatch = true
                current = SSHConfigFile.Block(patterns: [], line: lineNumber)
                file.notes.append(SSHConfigNote(kind: .skipped, line: lineNumber,
                                                message: "Match block skipped: Clack reads Host blocks only (and never runs exec)."))
                continue
            default:
                break
            }
            if inMatch { continue }

            if lower == "include" {
                let what = rest.trimmingCharacters(in: .whitespaces)
                file.notes.append(SSHConfigNote(kind: .skipped, line: lineNumber,
                                                message: "Include \(what) skipped: Clack can't open other files from here. Paste them too."))
                continue
            }
            guard !rest.trimmingCharacters(in: .whitespaces).isEmpty || !requiresValue(lower) else {
                problem("\(keyword) has no value.")
                continue
            }
            switch value(keyword: lower, spelled: keyword, rest: rest) {
            case .success(let value?):
                current.options.append(SSHConfigFile.Option(value: value, line: lineNumber))
            case .success(nil):
                // Not used by Clack: listed once.
                if let index = ignoredIndex[lower] {
                    file.ignored[index].lines.append(lineNumber)
                } else {
                    ignoredIndex[lower] = file.ignored.count
                    file.ignored.append((keyword: keyword, lines: [lineNumber]))
                }
            case .failure(let error):
                problem(error.message)
            }
        }
        finishBlock()
        return file
    }

    struct LineError: Error, Equatable { var message: String }

    private static func requiresValue(_ keyword: String) -> Bool {
        ["hostname", "user", "port", "identityfile", "proxyjump", "proxycommand", "localforward", "dynamicforward",
         "remoteforward", "remotecommand", "requesttty", "forwardagent"].contains(keyword)
    }

    /// The keyword, and what follows it (after whitespace and/or one `=`).
    static func splitKeyword(_ line: String) -> (String, String) {
        var keywordEnd = line.startIndex
        while keywordEnd < line.endIndex, !line[keywordEnd].isWhitespace, line[keywordEnd] != "=" {
            keywordEnd = line.index(after: keywordEnd)
        }
        var rest = line[keywordEnd...].drop(while: { $0 == " " || $0 == "\t" })
        if rest.hasPrefix("=") { rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" }) }
        return (String(line[..<keywordEnd]), String(rest).trimmingCharacters(in: .whitespaces))
    }

    /// Words, honouring double quotes; a word that starts with `#` ends the line.
    /// nil when a quote isn't closed.
    static func tokenize(_ text: String) -> [String]? {
        var words: [String] = []
        var word = ""
        var inWord = false
        var quoted = false
        for character in text {
            if quoted {
                if character == "\"" { quoted = false } else { word.append(character) }
                continue
            }
            if character == " " || character == "\t" {
                if inWord { words.append(word); word = ""; inWord = false }
                continue
            }
            if character == "#", !inWord { break }
            inWord = true
            if character == "\"" { quoted = true } else { word.append(character) }
        }
        if quoted { return nil }
        if inWord { words.append(word) }
        return words
    }

    /// The value of a recognised option; `.success(nil)` for one Clack doesn't use.
    static func value(keyword: String, spelled: String? = nil, rest: String) -> Result<SSHConfigValue?, LineError> {
        // RemoteCommand and ProxyCommand take the rest of the line as it is.
        if keyword == "remotecommand" {
            return .success(.remoteCommand(rest.lowercased() == "none" ? nil : rest))
        }
        if keyword == "proxycommand" {
            if rest.lowercased() == "none" { return .success(.proxyCommand(nil, hop: nil)) }
            return .success(.proxyCommand(rest, hop: jumpHop(fromProxyCommand: rest)))
        }
        guard let words = tokenize(rest) else { return .failure(LineError(message: "A quote isn't closed.")) }
        guard !words.isEmpty || !requiresValue(keyword) else {
            return .failure(LineError(message: "\(spelled ?? keyword) has no value."))
        }
        let first = words.first ?? ""
        switch keyword {
        case "hostname":
            return .success(.hostName(first))
        case "user":
            return .success(.user(first))
        case "port":
            guard let port = port(first) else { return .failure(LineError(message: "Port must be a number from 1 to 65535.")) }
            return .success(.port(port))
        case "identityfile":
            return .success(.identityFile(first))
        case "proxyjump":
            if first.lowercased() == "none" { return .success(.proxyJump([])) }
            // "a, b" (a space after the comma) is read as "a,b".
            return jumpChain(words.joined()).map { .proxyJump($0) }
        case "localforward":
            guard words.count >= 2 else {
                return .failure(LineError(message: "LocalForward needs a port to listen on and the host:port to reach, e.g. LocalForward 8080 localhost:80."))
            }
            return localForward(listen: words[0], destination: words[1]).map { .localForward($0) }
        case "dynamicforward":
            return listenSpec(first, keyword: "DynamicForward").map { .dynamicForward(SSHForwardSpec(bindAddress: $0.bind, listenPort: $0.port)) }
        case "remoteforward":
            return .success(.remoteForward)
        case "requesttty":
            return .success(.requestTTY(first.lowercased()))
        case "forwardagent":
            // yes, or a socket path / $VARIABLE (also yes, through that agent); no = no.
            return .success(.forwardAgent(!["no", "false"].contains(first.lowercased())))
        case "serveraliveinterval":
            return .success(.silent)
        default:
            return .success(nil)
        }
    }

    static func port(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text), (1...65535).contains(value)
        else { return nil }
        return value
    }

    // MARK: ProxyJump

    /// `a,b,c`: hops in the order they are gone through.
    static func jumpChain(_ text: String) -> Result<[SSHJumpHop], LineError> {
        var hops: [SSHJumpHop] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            guard let hop = jumpHop(String(part).trimmingCharacters(in: .whitespaces)) else {
                return .failure(LineError(message: "ProxyJump \u{201C}\(part)\u{201D} isn't [user@]host[:port]."))
            }
            hops.append(hop)
        }
        return .success(hops)
    }

    /// `[user@]host[:port]`, `user@[v6]:port`, `ssh://[user@]host[:port]`.
    static func jumpHop(_ input: String) -> SSHJumpHop? {
        var text = Substring(input)
        if text.lowercased().hasPrefix("ssh://") {
            text = text.dropFirst(6)
            if text.hasSuffix("/") { text = text.dropLast() }
        }
        var user: String?
        if let at = text.lastIndex(of: "@") {
            user = String(text[..<at])
            text = text[text.index(after: at)...]
            guard !(user ?? "").isEmpty else { return nil }
        }
        var host = text
        var port: Int?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            let after = text[text.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":"), let value = self.port(String(after.dropFirst())) else { return nil }
                port = value
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = text[..<colon]
            guard let value = self.port(String(text[text.index(after: colon)...])) else { return nil }
            port = value
        }
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "," }) else { return nil }
        return SSHJumpHop(user: user, host: String(host), port: port)
    }

    /// The jump host in `ssh [options] -W %h:%p [user@]host` (the way configs said
    /// ProxyJump before it existed). nil for any other command.
    static func jumpHop(fromProxyCommand command: String) -> SSHJumpHop? {
        guard let words = tokenize(command), words.first == "ssh" || words.first?.hasSuffix("/ssh") == true else { return nil }
        var hasW = false
        var destination: String?
        var port: Int?
        var user: String?
        var index = 1
        // Options of ssh(1) that take a value.
        let takesValue = Set("BbcDEeFIiJLlmOoPpQRSWw".map { "-" + String($0) })
        while index < words.count {
            let word = words[index]
            if word == "-W" {
                guard index + 1 < words.count, words[index + 1] == "%h:%p" else { return nil }
                hasW = true
                index += 2
            } else if word == "-p", index + 1 < words.count {
                port = self.port(words[index + 1])
                index += 2
            } else if word == "-l", index + 1 < words.count {
                user = words[index + 1]
                index += 2
            } else if takesValue.contains(word) {
                // Another option with a value (-i, -F, -J…): something Clack can't carry over.
                if ["-J", "-F", "-o", "-i"].contains(word) { return nil }
                index += 2
            } else if word.hasPrefix("-") {
                index += 1
            } else {
                guard destination == nil else { return nil }   // a command after the host
                destination = word
                index += 1
            }
        }
        guard hasW, let destination, var hop = jumpHop(destination) else { return nil }
        if let port { hop.port = port }
        if let user, hop.user == nil { hop.user = user }
        return hop
    }

    // MARK: Forwards

    /// `[bind:]port`, `[bind/]port`, `[v6]:port`, `*:port`.
    static func listenSpec(_ text: String, keyword: String) -> Result<(bind: String?, port: Int), LineError> {
        let problem = LineError(message: "\(keyword) \u{201C}\(text)\u{201D} isn't [address:]port.")
        let fields = forwardFields(text)
        if text.hasPrefix("/") || text.hasPrefix("~") {
            return .failure(LineError(message: "\(keyword) to a socket path isn't supported; Clack forwards TCP ports."))
        }
        switch fields?.count {
        case 1:
            guard let port = port(fields![0]) else { return .failure(problem) }
            return .success((nil, port))
        case 2:
            guard let port = port(fields![1]) else { return .failure(problem) }
            return .success((fields![0], port))
        default:
            return .failure(problem)
        }
    }

    static func localForward(listen: String, destination: String) -> Result<SSHForwardSpec, LineError> {
        switch listenSpec(listen, keyword: "LocalForward") {
        case .failure(let error): return .failure(error)
        case .success(let (bind, port)):
            if destination.hasPrefix("/") || destination.hasPrefix("~") {
                return .failure(LineError(message: "LocalForward to a socket path isn't supported; Clack forwards TCP ports."))
            }
            guard let fields = forwardFields(destination), fields.count == 2, !fields[0].isEmpty,
                  let destinationPort = self.port(fields[1]) else {
                return .failure(LineError(message: "LocalForward destination \u{201C}\(destination)\u{201D} isn't host:port."))
            }
            return .success(SSHForwardSpec(bindAddress: bind, listenPort: port,
                                           destinationHost: fields[0], destinationPort: destinationPort))
        }
    }

    /// Splits at `:` or `/`, keeping a `[v6:addr]` together (brackets removed). nil if a
    /// bracket isn't closed.
    static func forwardFields(_ text: String) -> [String]? {
        var fields: [String] = []
        var field = ""
        var bracketed = false
        for character in text {
            if bracketed {
                if character == "]" { bracketed = false } else { field.append(character) }
            } else if character == "[", field.isEmpty {
                bracketed = true
            } else if character == ":" || character == "/" {
                fields.append(field)
                field = ""
            } else {
                field.append(character)
            }
        }
        if bracketed { return nil }
        fields.append(field)
        return fields
    }
}

// MARK: - Resolving one host

/// What the config says for one host name, first obtained value winning.
struct SSHResolvedHost: Equatable {
    var hostName: String?
    var user: String?
    var port: Int?
    /// ProxyJump or ProxyCommand, whichever came first (they share a slot, as in ssh).
    var proxy: SSHConfigValue?
    var proxyLine: Int?
    var identityFiles: [String] = []
    var localForwards: [SSHConfigFile.Option] = []
    var dynamicForwards: [SSHConfigFile.Option] = []
    var remoteForwardLines: [Int] = []
    /// .some(nil) = `RemoteCommand none`.
    var remoteCommand: String??
    var requestTTY: String?
    var forwardAgent: Bool?
}

extension SSHConfigFile {
    /// The options that apply to `alias`, as ssh would see them for `ssh alias`.
    func resolve(_ alias: String) -> SSHResolvedHost {
        var resolved = SSHResolvedHost()
        for block in blocks where block.patterns.map({ Self.matches(alias, $0) }) ?? true {
            for option in block.options {
                switch option.value {
                case .hostName(let value): if resolved.hostName == nil { resolved.hostName = Self.expandHost(value, alias: alias) }
                case .user(let value): if resolved.user == nil { resolved.user = value }
                case .port(let value): if resolved.port == nil { resolved.port = value }
                case .identityFile(let value): resolved.identityFiles.append(value)
                case .proxyJump, .proxyCommand:
                    if resolved.proxy == nil { resolved.proxy = option.value; resolved.proxyLine = option.line }
                case .localForward: resolved.localForwards.append(option)
                case .dynamicForward: resolved.dynamicForwards.append(option)
                case .remoteForward: resolved.remoteForwardLines.append(option.line)
                case .remoteCommand(let value): if resolved.remoteCommand == nil { resolved.remoteCommand = .some(value) }
                case .requestTTY(let value): if resolved.requestTTY == nil { resolved.requestTTY = value }
                case .forwardAgent(let value): if resolved.forwardAgent == nil { resolved.forwardAgent = value }
                case .silent: break
                }
            }
        }
        return resolved
    }

    /// Names given in Host lines without wildcards or negation, in file order (first
    /// spelling, compared without case), with the line of their first Host line. These
    /// are the hosts a config defines; wildcard patterns only give defaults.
    var definedAliases: [(alias: String, line: Int)] {
        var seen = Set<String>()
        var aliases: [(String, Int)] = []
        for block in blocks {
            guard let patterns = block.patterns else { continue }
            for pattern in patterns where !pattern.negated && !pattern.isWildcard && !pattern.text.isEmpty {
                let key = pattern.text.lowercased()
                // One negated on its own line never matches that block: not a host.
                guard !seen.contains(key), Self.matches(pattern.text, patterns) else { continue }
                seen.insert(key)
                aliases.append((pattern.text, block.line))
            }
        }
        return aliases.map { (alias: $0.0, line: $0.1) }
    }

    /// Whether a Host line's patterns take `name`: one plain pattern matches and no
    /// negated one does.
    static func matches(_ name: String, _ patterns: [Pattern]) -> Bool {
        var matched = false
        for pattern in patterns where glob(pattern.text, name) {
            if pattern.negated { return false }
            matched = true
        }
        return matched
    }

    /// `*` any run of characters, `?` exactly one; without case.
    static func glob(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern.lowercased()), t = Array(text.lowercased())
        var pi = 0, ti = 0
        var star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// HostName's `%h` (the name as given) and `%%`.
    static func expandHost(_ value: String, alias: String) -> String {
        guard value.contains("%") else { return value }
        var out = ""
        var iterator = value.makeIterator()
        while let character = iterator.next() {
            guard character == "%" else { out.append(character); continue }
            switch iterator.next() {
            case "h": out += alias
            case "%": out.append("%")
            case let other?: out.append("%"); out.append(other)
            case nil: out.append("%")
            }
        }
        return out
    }
}
