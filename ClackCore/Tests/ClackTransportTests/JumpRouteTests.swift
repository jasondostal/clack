import XCTest
@testable import ClackTransport

final class JumpRouteTests: XCTestCase {
    private func host(_ name: String, via: HostProfile? = nil) -> HostProfile {
        HostProfile(name: name, hostname: name + ".example.net", username: "u", auth: .password, jumpHostID: via?.id)
    }

    private func lookup(_ hosts: [HostProfile]) -> (UUID) -> HostProfile? {
        { id in hosts.first { $0.id == id } }
    }

    func testDirectHostHasNoHops() throws {
        let web = host("web")
        XCTAssertEqual(try JumpRoute.resolve(web, lookup: lookup([web])), [])
    }

    func testChainIsOutermostFirst() throws {
        let edge = host("edge")
        let bastion = host("bastion", via: edge)
        let db = host("db", via: bastion)
        XCTAssertEqual(try JumpRoute.resolve(db, lookup: lookup([edge, bastion, db])).map(\.name), ["edge", "bastion"])
    }

    func testMissingJumpHostNamesTheHostThatPointsAtIt() {
        var web = host("web")
        web.jumpHostID = UUID()
        XCTAssertThrowsError(try JumpRoute.resolve(web, lookup: lookup([web]))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .missing(host: "web"))
            XCTAssertTrue("\(error)".contains("isn't on this device"), "\(error)")
        }
        // Further out: the hop whose own jump host is gone is named.
        var bastion = host("bastion")
        bastion.jumpHostID = UUID()
        let db = host("db", via: bastion)
        XCTAssertThrowsError(try JumpRoute.resolve(db, lookup: lookup([bastion, db]))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .missing(host: "bastion"))
        }
    }

    func testLoopsAreDetected() {
        var a = host("a")
        let b = host("b", via: a)
        a.jumpHostID = b.id
        XCTAssertThrowsError(try JumpRoute.resolve(a, lookup: lookup([a, b]))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .loop(names: ["a", "b", "a"]))
            XCTAssertTrue("\(error)".contains("a \u{2192} b \u{2192} a"), "\(error)")
        }
        // A loop further out that doesn't include the target.
        var c = host("c")
        let d = host("d", via: c)
        c.jumpHostID = d.id
        let target = host("target", via: c)
        XCTAssertThrowsError(try JumpRoute.resolve(target, lookup: lookup([c, d, target]))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .loop(names: ["target", "c", "d", "c"]))
        }
        // A host pointing at itself.
        var me = host("me")
        me.jumpHostID = me.id
        XCTAssertThrowsError(try JumpRoute.resolve(me, lookup: lookup([me]))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .loop(names: ["me", "me"]))
        }
    }

    func testDepthIsCapped() throws {
        var chain: [HostProfile] = [host("h0")]
        for i in 1...JumpRoute.maxHops { chain.append(host("h\(i)", via: chain.last)) }
        // maxHops jump hosts in front of the last: fine.
        XCTAssertEqual(try JumpRoute.resolve(chain.last!, lookup: lookup(chain)).count, JumpRoute.maxHops)
        chain.append(host("too-far", via: chain.last))
        XCTAssertThrowsError(try JumpRoute.resolve(chain.last!, lookup: lookup(chain))) { error in
            XCTAssertEqual(error as? JumpRoute.Failure, .tooLong(host: "too-far", limit: JumpRoute.maxHops))
        }
    }

    func testCandidatesExcludeSelfAndHostsThatWouldLoop() {
        let edge = host("edge")
        var bastion = host("bastion", via: edge)
        let db = host("db", via: bastion)
        let other = host("other")
        let all = [edge, bastion, db, other]
        // db goes through bastion: bastion may not pick db (loop), nor itself.
        XCTAssertEqual(JumpRoute.candidates(for: bastion, among: all).map(\.name), ["edge", "other"])
        // edge is in front of everything: none of them may be its jump host.
        XCTAssertEqual(JumpRoute.candidates(for: edge, among: all).map(\.name), ["other"])
        XCTAssertEqual(JumpRoute.candidates(for: db, among: all).map(\.name), ["edge", "bastion", "other"])
        // A new host (not saved yet) may pick any.
        XCTAssertEqual(JumpRoute.candidates(for: host("new"), among: all).count, 4)
        // An already broken loop elsewhere doesn't hang it.
        bastion.jumpHostID = db.id
        XCTAssertEqual(JumpRoute.candidates(for: other, among: [edge, bastion, db, other]).map(\.name), ["edge", "bastion", "db"])
    }
}

final class HostForwardingFieldsTests: XCTestCase {
    func testJumpHostAndForwardsRoundTrip() throws {
        let forwards = [
            PortForward(localPort: 8080, destinationHost: "localhost", destinationPort: 80, label: "web"),
            PortForward(kind: .dynamic, localPort: 1080),
        ]
        let h = HostProfile(name: "db", hostname: "db.internal", username: "u", auth: .password,
                            jumpHostID: UUID(), forwards: forwards)
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(back, h)
    }

    func testHostWithoutThemEncodesAsBefore() throws {
        let h = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .password)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(h)) as? [String: Any]
        XCTAssertEqual(Set(object?.keys.map { $0 } ?? []), ["id", "name", "hostname", "port", "username", "auth", "carrier"])
    }

    func testOldRecordDecodesWithNoJumpOrForwards() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"host.example","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"}"#
        let h = try JSONDecoder().decode(HostProfile.self, from: Data(old.utf8))
        XCTAssertNil(h.jumpHostID)
        XCTAssertEqual(h.forwards, [])
    }

    func testAForwardOfAnUnknownKindIsDroppedNotFatal() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"h","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh","forwards":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964F0","kind":"remote","localPort":1,"destinationHost":"x","destinationPort":2},{"id":"6F9619FF-8B86-D011-B42D-00C04FC964F1","kind":"local","localPort":8080,"destinationHost":"localhost","destinationPort":80}]}"#
        let h = try JSONDecoder().decode(HostProfile.self, from: Data(json.utf8))
        XCTAssertEqual(h.forwards.map(\.localPort), [8080])
    }
}
