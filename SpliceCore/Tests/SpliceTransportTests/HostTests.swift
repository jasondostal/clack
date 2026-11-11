import XCTest
@testable import SpliceTransport

final class HostTests: XCTestCase {
    func testHostProfileRoundTripsThroughJSON() throws {
        let h = HostProfile(name: "example", hostname: "host.example", username: "u",
                            auth: .key(id: UUID()), startupCommand: "tmux new -A -s main")
        let back = try JSONDecoder().decode(HostProfile.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(h, back)
    }
}
