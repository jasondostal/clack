import XCTest
@testable import ClackTransport

/// A host's agent forwarding setting: off by default, what it offers, and that hosts
/// without it read and write exactly as before it existed.
final class AgentForwardingSettingTests: XCTestCase {
    private let signIn = UUID(), extra1 = UUID(), extra2 = UUID()

    private func sortedJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    func testOffByDefault() {
        let host = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .key(id: signIn))
        XCTAssertEqual(host.agentForwarding, .off)
        XCTAssertFalse(host.agentForwarding.isEnabled)
        XCTAssertEqual(host.agentForwarding.confirmation, .ask)
        XCTAssertEqual(host.agentForwarding.offeredKeyIDs(signInKey: signIn), [], "off offers nothing")
    }

    func testOffersTheSignInKeyFirstThenTheExtrasOnce() {
        var setting = AgentForwarding(isEnabled: true)
        XCTAssertEqual(setting.offeredKeyIDs(signInKey: signIn), [signIn], "by default only the sign-in key")
        XCTAssertEqual(setting.offeredKeyIDs(signInKey: nil), [], "a password host offers nothing by default")
        setting.extraKeyIDs = [extra1, signIn, extra2, extra1]
        XCTAssertEqual(setting.offeredKeyIDs(signInKey: signIn), [signIn, extra1, extra2])
        XCTAssertEqual(setting.offeredKeyIDs(signInKey: nil), [extra1, signIn, extra2])
    }

    func testAHostWithoutItEncodesTheSameBytesAsBefore() throws {
        let host = HostProfile(id: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!, name: "n",
                               hostname: "host.example", username: "u", auth: .password)
        let text = try sortedJSON(host)
        XCTAssertEqual(text, #"{"auth":{"password":{}},"carrier":"ssh","hostname":"host.example","id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","port":22,"username":"u"}"#)
        // Turned on and off again with nothing else changed: the same bytes too.
        var toggled = host
        toggled.agentForwarding.isEnabled = true
        toggled.agentForwarding.isEnabled = false
        XCTAssertEqual(try sortedJSON(toggled), text)
    }

    func testRoundTripsAndOldRecordsReadAsOff() throws {
        let host = HostProfile(name: "n", hostname: "host.example", username: "u", auth: .key(id: signIn),
                               agentForwarding: AgentForwarding(isEnabled: true, extraKeyIDs: [extra1],
                                                                confirmation: .allowWhileConnected))
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(back, host)
        XCTAssertTrue(try sortedJSON(host).contains(#""agentForwarding":{"confirmation":"allowWhileConnected","extraKeyIDs":[""#))

        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"host.example","port":22,"username":"u","auth":{"password":{}},"carrier":"ssh"}"#
        XCTAssertEqual(try JSONDecoder().decode(HostProfile.self, from: Data(old.utf8)).agentForwarding, .off)
    }

    /// From a newer build: an unknown confirmation reads as ask; a setting that doesn't
    /// read at all reads as off; neither fails the host.
    func testUnreadableSettingsFallBackToTheSafeChoice() throws {
        let newer = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"h","port":22,"username":"u","auth":{"password":{}},"agentForwarding":{"isEnabled":true,"confirmation":"neverAsk","extraKeyIDs":["nope"]}}"#
        let host = try JSONDecoder().decode(HostProfile.self, from: Data(newer.utf8))
        XCTAssertEqual(host.agentForwarding, AgentForwarding(isEnabled: true, extraKeyIDs: [], confirmation: .ask))

        let broken = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","hostname":"h","port":22,"username":"u","auth":{"password":{}},"agentForwarding":"yes"}"#
        XCTAssertEqual(try JSONDecoder().decode(HostProfile.self, from: Data(broken.utf8)).agentForwarding, .off)
    }
}
