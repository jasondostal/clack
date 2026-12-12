import XCTest
@testable import Clack

// Quick connect takes pasted ssh commands and ssh:// links; an ssh:// link opens it filled in.

final class QuickConnectPasteTests: XCTestCase {
    private func address(_ text: String) -> QuickConnectAddress? { try? QuickConnectAddress.parse(text) }

    func testPastedSSHCommands() {
        XCTAssertEqual(address("ssh deploy@build.example.net -p 2222"),
                       QuickConnectAddress(username: "deploy", hostname: "build.example.net", port: 2222))
        XCTAssertEqual(address("ssh -p 2222 deploy@build.example.net"),
                       QuickConnectAddress(username: "deploy", hostname: "build.example.net", port: 2222))
        XCTAssertEqual(address("ssh -l ops bastion.example.net"),
                       QuickConnectAddress(username: "ops", hostname: "bastion.example.net", port: 22))
        XCTAssertEqual(address("  ssh -A -i ~/.ssh/key -o StrictHostKeyChecking=no ops@192.0.2.10 uptime "),
                       QuickConnectAddress(username: "ops", hostname: "192.0.2.10", port: 22), "options with values are skipped")
        XCTAssertEqual(address("ssh -p 2200 admin@[2001:db8::1]"),
                       QuickConnectAddress(username: "admin", hostname: "2001:db8::1", port: 2200))
        XCTAssertEqual(address("ssh ops@gate.example.net:2022 -p 2222")?.port, 2222, "-p wins, as in ssh")
    }

    func testEditorUsesSameDestinationAsQuickConnect() throws {
        for command in ["ssh -i ~/.ssh/id -p 2201 -l deploy server", "ssh -l deploy -p2201 server",
                        "ssh://deploy@server:2201/"] {
            let quick = try QuickConnectAddress.parse(command)
            let fields = try XCTUnwrap(HostAddressInput.split(command))
            XCTAssertEqual(fields.username, quick.username)
            XCTAssertEqual(fields.hostname, quick.hostname)
            XCTAssertEqual(fields.port, quick.port)
        }
    }

    func testInvalidPortsAndPathsNeverBecomeAnotherHost() {
        for text in ["u@host:path", "u@host/path", "u@[::1]:xyz", "u@[::1]junk", "ssh -p bad u@host"] {
            XCTAssertNil(address(text))
            XCTAssertNotNil(HostAddressInput.hostnameProblem(HostAddressInput.split(text)?.hostname ?? text))
        }
    }

    func testLinkDoesNotCopyPasswordToUsername() {
        XCTAssertEqual(QuickConnectAddress.normalized("ssh://ops:secret@box"), "ops@box")
        XCTAssertEqual(QuickConnectAddress.normalized("ssh://ops%3Asecret@box"), "ops@box")
        XCTAssertNil(address("ops:secret@box"))
    }

    func testBadPastesSayWhy() {
        XCTAssertThrowsError(try QuickConnectAddress.parse("ssh deploy@build.example.net -p 99999")) {
            XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .badPort)
        }
        XCTAssertThrowsError(try QuickConnectAddress.parse("ssh build.example.net")) {
            XCTAssertEqual($0 as? QuickConnectAddress.ParseError, .missingUser)
        }
        XCTAssertThrowsError(try QuickConnectAddress.parse("ssh -p 22"))
    }

    func testSSHLinksInTheField() {
        XCTAssertEqual(address("ssh://deploy@build.example.net:2222"),
                       QuickConnectAddress(username: "deploy", hostname: "build.example.net", port: 2222))
        XCTAssertEqual(address("SSH://deploy@build.example.net/"),
                       QuickConnectAddress(username: "deploy", hostname: "build.example.net", port: 22))
        XCTAssertEqual(address("ssh://first%2Elast;fingerprint=ssh-ed25519-abc@[2001:db8::2]:2200"),
                       QuickConnectAddress(username: "first.last", hostname: "2001:db8::2", port: 2200))
    }

    func testPlainAddressesAreUnchanged() {
        XCTAssertEqual(QuickConnectAddress.normalized(" pi@raspberrypi.local:2222 "), "pi@raspberrypi.local:2222")
        XCTAssertEqual(QuickConnectAddress.normalized("sshd@host.example.net"), "sshd@host.example.net")
    }
}

final class SSHLinkTests: XCTestCase {
    private func prefill(_ link: String) -> String? { QuickConnectAddress.prefill(from: URL(string: link)!) }

    func testALinkFillsInQuickConnect() {
        XCTAssertEqual(prefill("ssh://deploy@build.example.net:2222"), "deploy@build.example.net:2222")
        XCTAssertEqual(prefill("ssh://deploy@build.example.net"), "deploy@build.example.net")
        XCTAssertEqual(prefill("ssh://deploy@build.example.net:22/"), "deploy@build.example.net")
        XCTAssertEqual(prefill("ssh://admin@[2001:db8::1]:2200"), "admin@[2001:db8::1]:2200")
        XCTAssertEqual(prefill("ssh://o%40corp@gate.example.net"), "o@corp@gate.example.net")
    }

    func testALinkWithoutAUserFillsInTheHost() {
        XCTAssertEqual(prefill("ssh://build.example.net:2222"), "build.example.net:2222")
    }

    func testOtherLinksAreNotOurs() {
        XCTAssertNil(prefill("https://example.net"))
        XCTAssertNil(prefill("mosh://u@example.net"))
    }

    func testTheSchemeIsRegistered() throws {
        // Tests run inside the app, so the main bundle is Clack's.
        let types = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertTrue(types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("ssh") == true })
    }
}
