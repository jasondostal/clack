import XCTest
@testable import ClackTransport

final class HostTests: XCTestCase {
    func testHostProfileRoundTripsThroughJSON() throws {
        let h = HostProfile(name: "example", hostname: "host.example", username: "u",
                            auth: .key(id: UUID()), startupCommand: "tmux new -A -s main")
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(h, back)
    }

    func testHostSavedBeforeCarrierExistedDecodesAsSSH() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"host.example","port":22,"username":"u","auth":{"password":{}}}"#
        let h = try JSONDecoder().decode(HostProfile.self, from: Data(old.utf8))
        XCTAssertEqual(h.carrier, .ssh)
    }

    func testMoshCarrierRoundTrips() throws {
        let h = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .password, carrier: .mosh)
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(back.carrier, .mosh)
    }
}

final class HostGroupFieldTests: XCTestCase {
    func testGroupRoundTrips() throws {
        let h = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .password, group: "homelab")
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(back, h)
        XCTAssertEqual(back.group, "homelab")
    }

    func testAnUngroupedHostHasNoGroupKey() throws {
        let h = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .password)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(h)) as? [String: Any]
        XCTAssertNil(object?["group"])
    }

    func testARecordFromBeforeGroupsDecodesUngrouped() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"host.example","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"}"#
        XCTAssertNil(try JSONDecoder().decode(HostProfile.self, from: Data(old.utf8)).group)
    }
}
