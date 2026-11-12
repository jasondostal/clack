import ClackTransport
import XCTest
@testable import Clack

// Import from SSH config: the ssh_config parser (OpenSSH's reading rules), the import
// plan (hosts, jump hosts, duplicates, keys), and the store's one-step import and undo.
// Every name and address here is invented (example.net, RFC 5737).

private func parse(_ text: String) -> SSHConfigFile { SSHConfigParser.parse(text) }

private func resolved(_ text: String, _ alias: String) -> SSHResolvedHost { parse(text).resolve(alias) }

private func plan(_ text: String, existing: [HostProfile] = [], keys: [StoredKeyInfo] = []) -> SSHImportPlan {
    SSHConfigImporter.plan(text, existing: existing, keys: keys)
}

private func entry(_ plan: SSHImportPlan, _ name: String) -> SSHImportEntry? {
    plan.entries.first { $0.name == name }
}

// MARK: - Parser

final class SSHConfigParserTests: XCTestCase {
    func testABasicHostBlock() {
        let r = resolved("""
        Host bastion
            HostName bastion.example.net
            User ops
            Port 2222
        """, "bastion")
        XCTAssertEqual(r.hostName, "bastion.example.net")
        XCTAssertEqual(r.user, "ops")
        XCTAssertEqual(r.port, 2222)
    }

    func testKeywordsInAnyCaseWithEqualsTabsAndQuotes() {
        let text = "host db\n\tHOSTNAME=192.0.2.40\n\tuser = \"post gres\"\n  pOrT\t=\t2200\n  IdentityFile \"~/keys/my key\"\n"
        let r = resolved(text, "db")
        XCTAssertEqual(r.hostName, "192.0.2.40")
        XCTAssertEqual(r.user, "post gres")
        XCTAssertEqual(r.port, 2200)
        XCTAssertEqual(r.identityFiles, ["~/keys/my key"])
        XCTAssertTrue(parse(text).notes.isEmpty)
    }

    func testCRLFLineEndsAndAByteOrderMark() {
        let text = "\u{FEFF}Host a\r\n    HostName a.example.net\r\n    User u\r\n"
        let file = parse(text)
        XCTAssertEqual(file.definedAliases.map(\.alias), ["a"])
        XCTAssertEqual(file.resolve("a").hostName, "a.example.net")
        XCTAssertEqual(file.resolve("a").user, "u")
    }

    func testCommentsWholeLineAndTrailing() {
        let text = """
        # my hosts
          # indented comment
        Host a   # the first one
            HostName a.example.net # where it lives
            User "#notacomment"
        """
        let file = parse(text)
        XCTAssertEqual(file.definedAliases.map(\.alias), ["a"])
        XCTAssertEqual(file.resolve("a").hostName, "a.example.net")
        XCTAssertEqual(file.resolve("a").user, "#notacomment", "a quoted # is part of the value")
        XCTAssertTrue(file.notes.isEmpty)
    }

    func testSeveralPatternsWildcardsAndNegation() {
        let text = """
        Host web1 web2 *.example.net !skip.example.net
            User deploy
        Host * !bastion
            Port 2200
        Host bastion
            HostName bastion.example.net
        """
        let file = parse(text)
        XCTAssertEqual(file.definedAliases.map(\.alias), ["web1", "web2", "bastion"], "wildcards and negations aren't hosts")
        XCTAssertEqual(file.resolve("web2").user, "deploy")
        XCTAssertEqual(file.resolve("api.example.net").user, "deploy")
        XCTAssertNil(file.resolve("skip.example.net").user, "negated")
        XCTAssertEqual(file.resolve("web1").port, 2200)
        XCTAssertNil(file.resolve("bastion").port, "Host * !bastion doesn't apply to bastion")
    }

    func testANegatedPatternAloneMatchesNothing() {
        let file = parse("Host !a\n    User u\n")
        XCTAssertNil(file.resolve("a").user)
        XCTAssertNil(file.resolve("b").user, "a block needs a plain pattern to match")
    }

    func testFirstObtainedValueWinsSoHostStarAtTheEndGivesDefaults() {
        let text = """
        Host db
            User postgres
        Host *
            User ops
            Port 2222
        """
        XCTAssertEqual(resolved(text, "db").user, "postgres")
        XCTAssertEqual(resolved(text, "db").port, 2222, "a default from Host *")
        XCTAssertEqual(resolved(text, "other").user, "ops")
    }

    func testHostStarAtTheTopOverrides() {
        let text = """
        Host *
            User everyone
        Host db
            User postgres
        """
        XCTAssertEqual(resolved(text, "db").user, "everyone", "first obtained wins, as in ssh")
    }

    func testOptionsBeforeTheFirstHostApplyToAll() {
        let text = """
        User early
        Port 2022
        Host a
            User a-user
        """
        XCTAssertEqual(resolved(text, "a").user, "early")
        XCTAssertEqual(resolved(text, "a").port, 2022)
    }

    func testTheSameValueTwiceInOneBlockKeepsTheFirst() {
        XCTAssertEqual(resolved("Host a\n User one\n User two\n", "a").user, "one")
    }

    func testIdentityFilesAndForwardsAddUp() {
        let text = """
        Host a
            IdentityFile ~/.ssh/one
            LocalForward 8080 localhost:80
        Host *
            IdentityFile ~/.ssh/two
            LocalForward 9090 localhost:90
            DynamicForward 1080
        """
        let r = resolved(text, "a")
        XCTAssertEqual(r.identityFiles, ["~/.ssh/one", "~/.ssh/two"])
        XCTAssertEqual(r.localForwards.count, 2)
        XCTAssertEqual(r.dynamicForwards.count, 1)
    }

    func testMatchBlocksAreSkippedWithANoteAndNeverApplied() {
        let text = """
        Host a
            HostName a.example.net
        Match exec "touch /tmp/should-never-exist"
            User fromMatch
        Match host a
            Port 2222
        Host b
            User b-user
        """
        let file = parse(text)
        XCTAssertNil(file.resolve("a").user)
        XCTAssertNil(file.resolve("a").port)
        XCTAssertEqual(file.resolve("b").user, "b-user", "a Host after a Match is read again")
        XCTAssertEqual(file.notes.map(\.line), [3, 5])
        XCTAssertTrue(file.notes.allSatisfy { $0.kind == .skipped && $0.message.contains("Match") })
    }

    func testIncludeIsSkippedWithItsLine() {
        let file = parse("Include ~/.ssh/config.d/*\nHost a\n    Include other\n")
        XCTAssertEqual(file.notes.map(\.line), [1, 3])
        XCTAssertTrue(file.notes[0].message.contains("~/.ssh/config.d/*"))
        XCTAssertEqual(file.notes[0].kind, .skipped)
        XCTAssertEqual(file.notes[0].text.prefix(7), "Line 1:")
    }

    func testBadLinesPointAtTheirLine() {
        let text = """
        Host a
            Port abc
            Port 70000
            HostName
            User "unclosed
            HostName # only a comment
        Host
            User fine
        """
        let file = parse(text)
        let problems = file.notes.filter { $0.kind == .problem }
        XCTAssertEqual(problems.map(\.line), [2, 3, 4, 5, 6, 7])
        XCTAssertTrue(problems[0].message.contains("1 to 65535"), problems[0].message)
        XCTAssertTrue(problems[2].message.contains("HostName has no value"), problems[2].message)
        XCTAssertTrue(problems[3].message.contains("quote"))
        XCTAssertNil(file.resolve("a").port, "a bad value is dropped, not guessed")
    }

    func testIgnoredOptionsAreListedOnceWithTheirLinesAndServerAliveIsSilent() {
        let text = """
        Host a
            Compression yes
            ServerAliveInterval 30
            ControlMaster auto
        Host b
            compression no
        """
        let file = parse(text)
        XCTAssertEqual(file.ignored.map(\.keyword), ["Compression", "ControlMaster"])
        XCTAssertEqual(file.ignored.first?.lines, [2, 6])
        XCTAssertTrue(file.notes.isEmpty)
    }

    func testHostNameTokens() {
        let text = "Host web1 web2\n    HostName %h.example.net\nHost pct\n    HostName 100%%.example.net\n"
        XCTAssertEqual(resolved(text, "web2").hostName, "web2.example.net")
        XCTAssertEqual(resolved(text, "pct").hostName, "100%.example.net")
    }

    func testGlob() {
        let cases: [(String, String, Bool)] = [
            ("*", "anything", true), ("*.example.net", "a.example.net", true), ("*.example.net", "example.net", false),
            ("web?", "web1", true), ("web?", "web10", false), ("w*b*", "wxxbyy", true), ("A*", "abc", true),
            ("*a*a", "banana", true), ("ab", "abc", false), ("", "", true), ("**", "x", true),
        ]
        for (pattern, text, expected) in cases {
            XCTAssertEqual(SSHConfigFile.glob(pattern, text), expected, "\(pattern) vs \(text)")
        }
    }

    // MARK: ProxyJump and ProxyCommand

    func testProxyJumpForms() {
        let hops: [(String, SSHJumpHop?)] = [
            ("bastion", SSHJumpHop(user: nil, host: "bastion", port: nil)),
            ("ops@bastion", SSHJumpHop(user: "ops", host: "bastion", port: nil)),
            ("ops@bastion.example.net:2222", SSHJumpHop(user: "ops", host: "bastion.example.net", port: 2222)),
            ("ops@[2001:db8::1]:2200", SSHJumpHop(user: "ops", host: "2001:db8::1", port: 2200)),
            ("[2001:db8::1]", SSHJumpHop(user: nil, host: "2001:db8::1", port: nil)),
            ("ssh://ops@bastion:2222", SSHJumpHop(user: "ops", host: "bastion", port: 2222)),
            ("ssh://bastion/", SSHJumpHop(user: nil, host: "bastion", port: nil)),
            ("bastion:0", nil), ("bastion:abc", nil), ("@bastion", nil), ("", nil), ("[2001:db8::1", nil),
        ]
        for (text, expected) in hops {
            XCTAssertEqual(SSHConfigParser.jumpHop(text), expected, text)
        }
    }

    func testProxyJumpChainsAndNone() {
        let text = """
        Host a
            ProxyJump one, ops@two:2222,three
        Host b
            ProxyJump none
        Host c
            ProxyJump bad:port
        """
        let file = parse(text)
        guard case .proxyJump(let hops)? = file.resolve("a").proxy else { return XCTFail("no chain") }
        XCTAssertEqual(hops.map(\.host), ["one", "two", "three"])
        XCTAssertEqual(hops[1].user, "ops")
        XCTAssertEqual(hops[1].port, 2222)
        XCTAssertEqual(file.resolve("b").proxy, .proxyJump([]))
        XCTAssertNil(file.resolve("c").proxy)
        XCTAssertEqual(file.notes.map(\.line), [6])
    }

    func testProxyJumpAndProxyCommandShareOneSlot() {
        let text = """
        Host a
            ProxyCommand nc -X 5 -x proxy.example.net:1080 %h %p
        Host *
            ProxyJump bastion
        """
        guard case .proxyCommand(let command?, let hop)? = resolved(text, "a").proxy else { return XCTFail() }
        XCTAssertTrue(command.hasPrefix("nc"))
        XCTAssertNil(hop)
    }

    func testTheClassicSSHDashWProxyCommandIsAJumpHost() {
        XCTAssertEqual(SSHConfigParser.jumpHop(fromProxyCommand: "ssh -W %h:%p bastion"),
                       SSHJumpHop(user: nil, host: "bastion", port: nil))
        XCTAssertEqual(SSHConfigParser.jumpHop(fromProxyCommand: "ssh -q -p 2222 -l ops -W %h:%p bastion.example.net"),
                       SSHJumpHop(user: "ops", host: "bastion.example.net", port: 2222))
        XCTAssertEqual(SSHConfigParser.jumpHop(fromProxyCommand: "/usr/bin/ssh ops@bastion -W %h:%p"),
                       SSHJumpHop(user: "ops", host: "bastion", port: nil))
        XCTAssertNil(SSHConfigParser.jumpHop(fromProxyCommand: "ssh bastion nc %h %p"))
        XCTAssertNil(SSHConfigParser.jumpHop(fromProxyCommand: "ssh -i ~/k -W %h:%p bastion"), "a key Clack can't carry over")
        XCTAssertNil(SSHConfigParser.jumpHop(fromProxyCommand: "nc -x proxy:1080 %h %p"))
    }

    // MARK: Forwards

    func testLocalForwardForms() {
        let cases: [(String, String, SSHForwardSpec?)] = [
            ("8080", "localhost:80", SSHForwardSpec(bindAddress: nil, listenPort: 8080, destinationHost: "localhost", destinationPort: 80)),
            ("127.0.0.1:8080", "db.internal:5432", SSHForwardSpec(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "db.internal", destinationPort: 5432)),
            ("[::1]:8080", "[2001:db8::5]:80", SSHForwardSpec(bindAddress: "::1", listenPort: 8080, destinationHost: "2001:db8::5", destinationPort: 80)),
            ("*:8080", "localhost:80", SSHForwardSpec(bindAddress: "*", listenPort: 8080, destinationHost: "localhost", destinationPort: 80)),
            ("8080", "localhost/80", SSHForwardSpec(bindAddress: nil, listenPort: 8080, destinationHost: "localhost", destinationPort: 80)),
            ("8080", "localhost:0", nil), ("0", "localhost:80", nil), ("8080", "localhost", nil), ("8080", ":80", nil),
            ("/tmp/sock", "localhost:80", nil), ("8080", "/var/run/app.sock", nil), ("[::1:8080", "localhost:80", nil),
        ]
        for (listen, destination, expected) in cases {
            let result = try? SSHConfigParser.localForward(listen: listen, destination: destination).get()
            XCTAssertEqual(result, expected, "\(listen) \(destination)")
        }
    }

    func testForwardLinesThatCantBeUsedSayWhy() {
        let text = """
        Host a
            LocalForward 8080
            LocalForward 8080:localhost:80
            DynamicForward abc
            LocalForward /tmp/app.sock localhost:80
            DynamicForward 1080
        """
        let file = parse(text)
        XCTAssertEqual(file.notes.map(\.line), [2, 3, 4, 5])
        XCTAssertTrue(file.notes[0].message.contains("needs a port to listen on"))
        XCTAssertTrue(file.notes[3].message.contains("socket"))
        XCTAssertEqual(file.resolve("a").dynamicForwards.count, 1)
    }

    func testDynamicForwardForms() {
        let cases: [(String, (String?, Int)?)] = [
            ("1080", (nil, 1080)), ("localhost:1080", ("localhost", 1080)), ("[::1]:1080", ("::1", 1080)),
            ("*:1080", ("*", 1080)), ("0.0.0.0/1080", ("0.0.0.0", 1080)), ("x", nil), ("70000", nil),
        ]
        for (text, expected) in cases {
            let result = try? SSHConfigParser.listenSpec(text, keyword: "DynamicForward").get()
            XCTAssertEqual(result?.bind, expected?.0, text)
            XCTAssertEqual(result?.port, expected?.1, text)
        }
        XCTAssertFalse(SSHForwardSpec(bindAddress: "localhost", listenPort: 1).bindsBeyondLoopback)
        XCTAssertFalse(SSHForwardSpec(bindAddress: "::1", listenPort: 1).bindsBeyondLoopback)
        XCTAssertTrue(SSHForwardSpec(bindAddress: "*", listenPort: 1).bindsBeyondLoopback)
        XCTAssertTrue(SSHForwardSpec(bindAddress: "0.0.0.0", listenPort: 1).bindsBeyondLoopback)
    }

    func testOtherRecognisedOptions() {
        let text = """
        Host a
            RemoteCommand tmux new -A -s main # kept as written
            RequestTTY force
            ForwardAgent yes
            RemoteForward 9000 localhost:9000
        Host b
            RemoteCommand none
            ForwardAgent no
        Host c
            ForwardAgent $SSH_AUTH_SOCK
        """
        let file = parse(text)
        XCTAssertEqual(file.resolve("a").remoteCommand, .some("tmux new -A -s main # kept as written"))
        XCTAssertEqual(file.resolve("a").requestTTY, "force")
        XCTAssertEqual(file.resolve("a").forwardAgent, true)
        XCTAssertEqual(file.resolve("a").remoteForwardLines, [5])
        XCTAssertEqual(file.resolve("b").remoteCommand, .some(nil))
        XCTAssertEqual(file.resolve("b").forwardAgent, false)
        XCTAssertEqual(file.resolve("c").forwardAgent, true, "an agent socket means yes")
    }

    // MARK: Size

    func testAHugeConfigParsesAndPlansQuickly() {
        var text = "Host *\n    User ops\n    ServerAliveInterval 30\n"
        for index in 0..<2_000 {
            text += "Host node\(index)\n    HostName 198.51.100.\(index % 250 + 1)\n    Port \(2000 + index)\n    ProxyJump node\(max(0, index - 1))\n"
        }
        let start = Date()
        let file = parse(text)
        XCTAssertEqual(file.definedAliases.count, 2_000)
        let result = SSHConfigImporter.plan(text, existing: [], keys: [])
        XCTAssertEqual(result.entries.count, SSHConfigImporter.limit)
        XCTAssertEqual(result.omitted, 2_000 - SSHConfigImporter.limit)
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    func testTextOverTheLimitIsNotRead() {
        let text = String(repeating: "# padding padding padding padding\n", count: SSHConfigParser.maxBytes / 30)
        let file = parse(text + "Host a\n")
        XCTAssertTrue(file.tooLarge)
        XCTAssertTrue(file.blocks.isEmpty)
        XCTAssertTrue(SSHConfigImporter.plan(text, existing: [], keys: []).tooLarge)
    }
}

// MARK: - Planning

final class SSHImportPlanTests: XCTestCase {
    private let sample = """
    Host db
        HostName 192.0.2.40
        User postgres
        ProxyJump bastion
        LocalForward 5432 localhost:5432
    Host bastion
        HostName bastion.example.net
        User ops
    Host *.example.net
        User deploy
    Host *
        Port 22
    """

    func testDefinedHostsAreOfferedAndWildcardsAreNot() {
        let p = plan(sample)
        XCTAssertEqual(Set(p.entries.map(\.name)), ["db", "bastion"])
        XCTAssertTrue(p.entries.allSatisfy(\.isDefined))
    }

    func testJumpHostsComeBeforeTheHostsThatUseThem() throws {
        let p = plan(sample)
        XCTAssertEqual(p.entries.map(\.name), ["bastion", "db"], "bastion is created first though db comes first in the file")
        let db = try XCTUnwrap(entry(p, "db"))
        XCTAssertEqual(db.upstream, entry(p, "bastion")?.id)
        let changes = p.changes(SSHImportChoices())
        XCTAssertEqual(changes.created.map(\.name), ["bastion", "db"])
        XCTAssertEqual(changes.created[1].jumpHostID, changes.created[0].id)
        XCTAssertEqual(changes.created[1].forwards.map(\.summary), ["5432 \u{2192} localhost:5432"])
        XCTAssertEqual(changes.created[0].port, 22)
    }

    func testAJumpHostTheConfigDoesntDefineIsCreatedWithItsAddressAlone() throws {
        let p = plan("Host db\n    User u\n    ProxyJump ops@gate.example.net:2222\n")
        let gate = try XCTUnwrap(p.entries.first)
        XCTAssertFalse(gate.isDefined)
        XCTAssertEqual(gate.name, "gate.example.net")
        XCTAssertEqual(gate.hostname, "gate.example.net")
        XCTAssertEqual(gate.user, "ops")
        XCTAssertEqual(gate.port, 2222)
        XCTAssertEqual(entry(p, "db")?.upstream, gate.id)
    }

    func testAJumpHostGetsWildcardDefaults() {
        let p = plan("Host db\n    User u\n    ProxyJump gate.example.net\nHost *.example.net\n    User deploy\n")
        XCTAssertEqual(entry(p, "gate.example.net")?.user, "deploy")
    }

    func testAChainGoesThroughEachHopInTurn() throws {
        let p = plan("""
        Host target
            User t
            ProxyJump outer,inner
        Host outer
            HostName outer.example.net
            User o
        Host inner
            HostName inner.example.net
            User i
        """)
        let changes = p.changes(SSHImportChoices())
        let byName = Dictionary(changes.created.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let target = try XCTUnwrap(byName["target"])
        let lookup: (UUID) -> HostProfile? = { id in changes.created.first { $0.id == id } }
        XCTAssertEqual(try JumpRoute.resolve(target, lookup: lookup).map(\.hostname), ["outer.example.net", "inner.example.net"])
        // inner reached through outer is its own entry; inner as the config defines it connects directly.
        XCTAssertNotNil(byName["inner"])
        XCTAssertEqual(byName["inner via outer"]?.jumpHostID, byName["outer"]?.id)
        XCTAssertNil(byName["inner"]?.jumpHostID, "Host inner itself doesn't go through outer")
        XCTAssertEqual(changes.created.filter { $0.hostname == "inner.example.net" }.count, 2)
    }

    func testLoopsAreBrokenOnceWithANote() throws {
        let p = plan("""
        Host a
            User u
            ProxyJump b
        Host b
            User u
            ProxyJump a
        Host self
            User u
            ProxyJump self
        """)
        XCTAssertEqual(Set(p.entries.map(\.name)), ["a", "b", "self"])
        XCTAssertEqual(p.notes.filter { $0.message.contains("loop") }.count, 2)
        let changes = p.changes(SSHImportChoices())
        let lookup: (UUID) -> HostProfile? = { id in changes.created.first { $0.id == id } }
        for host in changes.created {
            XCTAssertNoThrow(try JumpRoute.resolve(host, lookup: lookup), host.name)
        }
        XCTAssertNil(changes.created.first { $0.name == "self" }?.jumpHostID)
    }

    func testOneHostUnderSeveralNamesIsOneEntry() {
        let p = plan("Host web www\n    HostName web.example.net\n    User deploy\n")
        XCTAssertEqual(p.entries.count, 1)
        XCTAssertEqual(p.entries.first?.name, "web")
        XCTAssertEqual(p.entries.first?.otherAliases, ["www"])
    }

    private let severalWaysIn = """
        Host box
            HostName 192.0.2.33
            User ops
        Host box-web
            HostName 192.0.2.33
            User ops
            LocalForward 8080 127.0.0.1:8080
        Host far
            HostName 192.0.2.32
            User ops
        Host far-via-box
            HostName 192.0.2.32
            User ops
            ProxyJump box
        """

    func testSeveralNamesForAnAddressOnlyMatchASavedHostOfTheSameName() throws {
        // First import: the user already has BOX and FAR saved under their own names.
        let box = HostProfile(name: "BOX", hostname: "192.0.2.33", username: "ops", auth: .password, carrier: .mosh)
        let far = HostProfile(name: "Far", hostname: "192.0.2.32", username: "ops", auth: .password, carrier: .mosh)
        let p = plan(severalWaysIn, existing: [box, far])
        XCTAssertEqual(p.duplicate(of: try XCTUnwrap(entry(p, "box")), SSHImportChoices())?.id, box.id)
        XCTAssertEqual(p.duplicate(of: try XCTUnwrap(entry(p, "far")), SSHImportChoices())?.id, far.id)
        XCTAssertNil(p.duplicate(of: try XCTUnwrap(entry(p, "box-web")), SSHImportChoices()), "another way in, not the saved host")
        XCTAssertNil(p.duplicate(of: try XCTUnwrap(entry(p, "far-via-box")), SSHImportChoices()))
        let changes = p.changes(SSHImportChoices())
        XCTAssertEqual(Set(changes.created.map(\.name)), ["box-web", "far-via-box"])
        XCTAssertTrue(changes.updated.isEmpty)
        // far-via-box goes through the SAVED box (the skipped duplicate), not a new one.
        XCTAssertEqual(changes.created.first { $0.name == "far-via-box" }?.jumpHostID, box.id)
    }

    func testImportingAgainUpdatesEachHostUnderItsOwnName() throws {
        let first = plan(severalWaysIn).changes(SSHImportChoices()).created
        XCTAssertEqual(first.count, 4)
        let p = plan(severalWaysIn, existing: first)
        var choices = SSHImportChoices()
        for item in p.entries {
            XCTAssertEqual(p.duplicate(of: item, choices)?.name, item.name, "\(item.name) is matched to the host saved as \(item.name)")
            choices.duplicates[item.id] = .update
        }
        let changes = p.changes(choices)
        XCTAssertTrue(changes.created.isEmpty)
        // Only hosts the config would change are listed; here nothing changed, so every
        // one that is listed must still be itself (none took another's settings).
        let saved = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0) })
        XCTAssertEqual(Set(changes.updated.map(\.id)).count, changes.updated.count, "no saved host is updated twice")
        for host in changes.updated {
            XCTAssertEqual(host, saved[host.id], "\(host.name) is unchanged by importing the same config again")
        }
    }

    func testNamesForOneBoxThatConnectDifferentlyAreSeparateHosts() throws {
        let p = plan("""
        Host box
            HostName 192.0.2.33
            User ops
        Host box-web
            HostName 192.0.2.33
            User ops
            LocalForward 8080 127.0.0.1:8080
        Host box-printer
            HostName 192.0.2.33
            User ops
            LocalForward 8077 192.0.2.77:80
        Host box-tmux
            HostName 192.0.2.33
            User ops
            RemoteCommand tmux new -A -s main
        Host box-again
            HostName 192.0.2.33
            User ops
        """)
        XCTAssertEqual(p.entries.map(\.name), ["box", "box-web", "box-printer", "box-tmux"])
        XCTAssertEqual(try XCTUnwrap(entry(p, "box")).otherAliases, ["box-again"], "same box, same way in: still one host")
        let created = p.changes(SSHImportChoices()).created
        XCTAssertEqual(created.first { $0.name == "box-web" }?.forwards.map(\.localPort), [8080])
        XCTAssertEqual(created.first { $0.name == "box-printer" }?.forwards.map(\.localPort), [8077])
        XCTAssertEqual(created.first { $0.name == "box-tmux" }?.startupCommand, "tmux new -A -s main")
        XCTAssertEqual(created.first { $0.name == "box" }?.forwards, [])
    }

    func testDuplicatesAreSkippedByDefaultAndStillServeAsJumpHosts() throws {
        let saved = HostProfile(name: "my bastion", hostname: "BASTION.example.net", username: "ops", auth: .password)
        let p = plan(sample, existing: [saved])
        let bastion = try XCTUnwrap(entry(p, "bastion"))
        XCTAssertEqual(p.duplicate(of: bastion, SSHImportChoices())?.id, saved.id, "hostname compared without case")
        XCTAssertEqual(p.duplicateChoice(for: bastion, SSHImportChoices()), .skip)
        let changes = p.changes(SSHImportChoices())
        XCTAssertEqual(changes.created.map(\.name), ["db"])
        XCTAssertEqual(changes.created[0].jumpHostID, saved.id, "db goes through the saved bastion")
        XCTAssertTrue(changes.updated.isEmpty)
    }

    func testUpdateTakesTheConfigsValuesIntoTheSavedHost() throws {
        var saved = HostProfile(name: "database", hostname: "192.0.2.40", username: "postgres", auth: .password,
                                startupCommand: "psql", carrier: .mosh, group: "work")
        saved.forwards = [PortForward(localPort: 1, destinationHost: "x", destinationPort: 1)]
        let p = plan(sample, existing: [saved])
        var choices = SSHImportChoices()
        choices.duplicates[try XCTUnwrap(entry(p, "db")).id] = .update
        let changes = p.changes(choices)
        XCTAssertEqual(changes.created.map(\.name), ["bastion"])
        let updated = try XCTUnwrap(changes.updated.first)
        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(updated.name, "database", "the name stays")
        XCTAssertEqual(updated.group, "work", "the group stays")
        XCTAssertEqual(updated.carrier, .mosh, "the carrier stays")
        XCTAssertEqual(updated.startupCommand, "psql", "the config says no command: kept")
        XCTAssertEqual(updated.jumpHostID, changes.created[0].id)
        XCTAssertEqual(updated.forwards.map(\.localPort), [5432])
    }

    func testTheChosenKeyGoesOnCreatedHostsThatNameNone() throws {
        let key = UUID()
        let p = plan(sample)
        XCTAssertTrue(p.changes(SSHImportChoices()).created.allSatisfy { $0.auth == .password },
                      "no choice: password, as before")
        var choices = SSHImportChoices()
        choices.defaultKeyID = key
        let created = p.changes(choices).created
        XCTAssertFalse(created.isEmpty)
        for host in created {
            let named = try XCTUnwrap(entry(p, host.name)).keyID
            XCTAssertEqual(host.auth, .key(id: named ?? key), "\(host.name): its own key if the config named one, else the chosen key")
        }
    }

    func testTheChosenKeyDoesNotChangeAnUpdatedHost() throws {
        let saved = HostProfile(name: "db", hostname: "192.0.2.40", username: "postgres", auth: .password)
        let p = plan(sample, existing: [saved])
        var choices = SSHImportChoices()
        choices.defaultKeyID = UUID()
        choices.duplicates[try XCTUnwrap(entry(p, "db")).id] = .update
        XCTAssertEqual(p.changes(choices).updated.first?.auth, .password, "an existing host keeps how it signs in")
    }

    func testAddAnywayCreatesASecondHost() throws {
        let saved = HostProfile(name: "db", hostname: "192.0.2.40", username: "postgres", auth: .password)
        let p = plan(sample, existing: [saved])
        var choices = SSHImportChoices()
        choices.duplicates[try XCTUnwrap(entry(p, "db")).id] = .addAnyway
        XCTAssertEqual(p.changes(choices).created.map(\.name), ["bastion", "db"])
    }

    func testAnUpdateThatWouldMakeALoopConnectsDirectly() throws {
        // Saved: gate goes through db. The config says db goes through gate.
        let db = HostProfile(name: "db", hostname: "db.example.net", username: "u", auth: .password)
        let gate = HostProfile(name: "gate", hostname: "gate.example.net", username: "u", auth: .password, jumpHostID: db.id)
        let p = plan("Host db\n    HostName db.example.net\n    User u\n    ProxyJump gate\nHost gate\n    HostName gate.example.net\n    User u\n",
                     existing: [db, gate])
        var choices = SSHImportChoices()
        for e in p.entries { choices.duplicates[e.id] = .update }
        let changes = p.changes(choices)
        XCTAssertEqual(changes.loopsBroken, ["db"])
        XCTAssertNil(changes.updated.first { $0.id == db.id }?.jumpHostID)
    }

    func testAJumpHostThatIsNeededStaysInWhenSwitchedOff() throws {
        let p = plan(sample)
        let bastion = try XCTUnwrap(entry(p, "bastion"))
        let db = try XCTUnwrap(entry(p, "db"))
        var choices = SSHImportChoices()
        choices.excluded = [bastion.id]
        XCTAssertEqual(p.neededBy(choices)[bastion.id], [db.id])
        XCTAssertTrue(p.isIncluded(bastion, choices))
        XCTAssertEqual(p.changes(choices).created.count, 2)
        choices.excluded = [bastion.id, db.id]
        XCTAssertFalse(p.isIncluded(bastion, choices))
        XCTAssertTrue(p.changes(choices).isEmpty)
    }

    func testHostsWithoutAUserWaitForOne() throws {
        let p = plan("Host a\n    HostName a.example.net\nHost b\n    User bee\n")
        var choices = SSHImportChoices()
        XCTAssertEqual(p.missingUsers(choices).map(\.name), ["a"])
        XCTAssertEqual(p.changes(choices).created.map(\.name), ["b"], "a is left out until it has a user")
        choices.defaultUser = "  has space "
        XCTAssertEqual(p.missingUsers(choices).map(\.name), ["a"], "a user can't contain spaces")
        choices.defaultUser = " ops "
        XCTAssertTrue(p.missingUsers(choices).isEmpty)
        XCTAssertEqual(p.changes(choices).created.first?.username, "ops")
        choices.excluded = [try XCTUnwrap(entry(p, "a")).id]
        choices.defaultUser = ""
        XCTAssertTrue(p.missingUsers(choices).isEmpty, "switched off: no user needed")
    }

    func testIdentityFileMatchesAKeyByName() throws {
        let laptop = StoredKeyInfo(id: UUID(), name: "laptop ed25519")
        let work = StoredKeyInfo(id: UUID(), name: "Work-Key")
        let p = plan("""
        Host a
            User u
            IdentityFile ~/.ssh/laptop_ed25519
        Host b
            User u
            IdentityFile ~/.ssh/missing
            IdentityFile ~/.ssh/work_key.pem
        Host c
            User u
            IdentityFile ~/.ssh/id_rsa
        Host d
            User u
        """, keys: [laptop, work])
        XCTAssertEqual(entry(p, "a")?.credential, .key(name: "laptop ed25519"))
        XCTAssertEqual(entry(p, "b")?.keyID, work.id, "the first file that matches")
        XCTAssertEqual(entry(p, "c")?.credential, .keyNotFound(file: "id_rsa"))
        XCTAssertTrue(entry(p, "c")?.notes.contains { $0.contains("id_rsa") } == true)
        XCTAssertEqual(entry(p, "d")?.credential, .password)
        let changes = p.changes(SSHImportChoices())
        XCTAssertEqual(changes.created.first { $0.name == "a" }?.auth, .key(id: laptop.id))
        XCTAssertEqual(changes.created.first { $0.name == "c" }?.auth, .password, "until a key is picked")
        XCTAssertEqual(SSHConfigImporter.keyMatchName("~/.ssh/ID-Ed25519.pub"), "ided25519")
    }

    func testWhatIsntImportedIsSaidPerHost() throws {
        let p = plan("""
        Host a
            User u
            RemoteCommand tmux new -A -s main
            RequestTTY no
            RemoteForward 9000 localhost:9000
            ForwardAgent yes
            ProxyCommand nc -x proxy.example.net:1080 %h %p
            LocalForward 0.0.0.0:8080 localhost:80
            LocalForward 8080 localhost:81
        """)
        let a = try XCTUnwrap(entry(p, "a"))
        XCTAssertEqual(a.startupCommand, "tmux new -A -s main")
        let notes = a.notes.joined(separator: "\n")
        for word in ["RequestTTY", "RemoteForward", "ForwardAgent", "ProxyCommand", "0.0.0.0", "already forwarded"] {
            XCTAssertTrue(notes.contains(word), word)
        }
        XCTAssertEqual(a.forwards.count, 1)
        XCTAssertEqual(a.forwardAgent, true)
    }

    func testForwardAgentIsNotCarriedOverUntilTheHostHasAField() {
        var host = HostProfile(name: "a", hostname: "a", username: "u", auth: .password)
        let before = host
        XCTAssertFalse(SSHConfigImporter.applyForwardAgent(true, to: &host))
        XCTAssertEqual(host, before)
    }

    func testMoshAndTheGroupGoOnCreatedHostsOnly() throws {
        let saved = HostProfile(name: "db", hostname: "192.0.2.40", username: "postgres", auth: .password)
        let p = plan(sample, existing: [saved])
        var choices = SSHImportChoices()
        choices.useMosh = true
        choices.group = "Imported"
        choices.duplicates[try XCTUnwrap(entry(p, "db")).id] = .update
        let changes = p.changes(choices)
        XCTAssertEqual(changes.created.map(\.carrier), [.mosh])
        XCTAssertEqual(changes.created.map(\.group), ["Imported"])
        XCTAssertEqual(changes.updated.first?.carrier, .ssh)
        XCTAssertNil(changes.updated.first?.group)
    }

    func testAnEmptyOrWildcardOnlyConfigOffersNothing() {
        XCTAssertTrue(plan("").entries.isEmpty)
        XCTAssertTrue(plan("Host *\n    User u\nHost *.example.net\n    Port 2\n").entries.isEmpty)
    }
}

// MARK: - Store: one step in, one step back

@MainActor
final class HostImportStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func host(_ name: String) -> HostProfile {
        HostProfile(name: name, hostname: name + ".example.net", username: "u", auth: .password)
    }

    func testImportAddsAtTheEndInOrderAndSavesOnce() throws {
        let store = HostStore(directory: directory)
        try store.save(host("existing"))
        var saves = 0
        var changed: Set<UUID> = []
        store.onLocalChange = { saves += 1; changed.formUnion($0) }
        let bastion = host("bastion")
        var db = host("db")
        db.jumpHostID = bastion.id
        let receipt = try store.importHosts(created: [bastion, db], updated: [])
        XCTAssertEqual(store.hosts.map(\.name), ["existing", "bastion", "db"])
        XCTAssertEqual(saves, 1, "one change for the whole import")
        XCTAssertTrue(changed.isSuperset(of: [bastion.id, db.id]))
        XCTAssertEqual(receipt.created, [bastion.id, db.id])
        XCTAssertEqual(HostStore(directory: directory).hosts.map(\.name), ["existing", "bastion", "db"])
    }

    func testUndoTakesItAllBackInOneStep() throws {
        let store = HostStore(directory: directory)
        let saved = host("saved")
        let rider = HostProfile(name: "rider", hostname: "rider.example.net", username: "u", auth: .password)
        try store.save(saved)
        try store.save(rider)
        var updated = saved
        updated.startupCommand = "htop"
        let bastion = host("bastion")
        let receipt = try store.importHosts(created: [bastion], updated: [updated])
        // Something made since goes through the imported bastion.
        var riding = try XCTUnwrap(store.host(id: rider.id))
        riding.jumpHostID = bastion.id
        try store.save(riding)

        var saves = 0
        store.onLocalChange = { _ in saves += 1 }
        try store.undoImport(receipt)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(store.hosts.map(\.name), ["saved", "rider"])
        XCTAssertNil(store.host(id: saved.id)?.startupCommand, "the update is taken back")
        XCTAssertNil(store.host(id: rider.id)?.jumpHostID, "connects directly once its jump host is gone")
        XCTAssertEqual(store.record(for: bastion.id)?.isDeleted, true, "the removal syncs as a delete")
        XCTAssertEqual(HostStore(directory: directory).hosts.map(\.name), ["saved", "rider"])
    }

    func testUndoKeepsAnEditMadeSinceTheImport() throws {
        let store = HostStore(directory: directory)
        let saved = host("saved")
        try store.save(saved)
        var updated = saved
        updated.port = 2222
        let receipt = try store.importHosts(created: [], updated: [updated])
        var edited = try XCTUnwrap(store.host(id: saved.id))
        edited.name = "renamed since"
        try store.save(edited)
        try store.undoImport(receipt)
        XCTAssertEqual(store.host(id: saved.id)?.name, "renamed since")
        XCTAssertEqual(store.host(id: saved.id)?.port, 2222)
    }

    func testAFailedSaveImportsNothing() throws {
        // The "directory" is a file: saving can't work.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocked = directory.appendingPathComponent("blocked")
        try Data("x".utf8).write(to: blocked)
        let store = HostStore(directory: blocked)
        XCTAssertThrowsError(try store.importHosts(created: [host("a"), host("b")], updated: []))
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertTrue(store.recordIDs.isEmpty)
    }

    func testAPlanThroughTheStoreAndBack() throws {
        let store = HostStore(directory: directory)
        try store.save(HostProfile(name: "nas", hostname: "nas.local", port: 2222, username: "admin", auth: .password))
        let p = SSHConfigImporter.plan(SSHConfigImportView.debugSample, existing: store.hosts, keys: [])
        let changes = p.changes(SSHImportChoices())
        XCTAssertFalse(changes.created.contains { $0.hostname == "nas.local" }, "the duplicate is skipped")
        let receipt = try store.importHosts(created: changes.created, updated: changes.updated)
        XCTAssertEqual(store.hosts.count, 1 + changes.created.count)
        for host in store.hosts {
            XCTAssertNoThrow(try JumpRoute.resolve(host, lookup: { store.host(id: $0) }), host.name)
        }
        try store.undoImport(receipt)
        XCTAssertEqual(store.hosts.map(\.name), ["nas"])
    }
}
