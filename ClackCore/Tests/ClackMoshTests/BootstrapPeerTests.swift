import Foundation
import ClackSSH
import ClackTransport
import XCTest
@testable import ClackMosh

/// Where UDP goes (the address the SSH login reached), the launcher seam, and -p.
final class BootstrapPeerTests: XCTestCase {
    func testPortRangeOption() {
        var options = MoshServerOptions.default
        options.networkTimeoutSeconds = 0
        options.udpPorts = 60100...60110
        XCTAssertEqual(MoshBootstrap.command(options: options, startupCommand: nil),
                       "mosh-server new -s -p 60100:60110 -c 256 -l LANG=C.UTF-8")
        options.udpPorts = 60555...60555
        XCTAssertEqual(MoshBootstrap.command(options: options, startupCommand: nil),
                       "mosh-server new -s -p 60555 -c 256 -l LANG=C.UTF-8")
    }

    func testMarkerLineIsParsedAndQuoted() {
        let wrapped = PTYScrapeLauncher.command(wrapping: "mosh-server new")
        XCTAssertEqual(wrapped, "printf 'CLACK-SSH-CONNECTION %s\\n' \"$SSH_CONNECTION\"; mosh-server new")
        let output = "\r\nCLACK-SSH-CONNECTION 198.51.100.4 50123 192.0.2.10 22\r\n\r\nMOSH CONNECT 60001 QZBB1LsUSok0qYnqUKaA0w\r\n"
        XCTAssertEqual(PTYScrapeLauncher.sshServerAddress(in: output), "192.0.2.10")
        XCTAssertEqual(MoshBootstrap.parse(output)?.port, 60001, "the marker does not disturb the connect line")
        XCTAssertEqual(PTYScrapeLauncher.sshServerAddress(in: "CLACK-SSH-CONNECTION 2001:db8::1 50123 2001:db8::2 22\n"), "2001:db8::2")
        XCTAssertNil(PTYScrapeLauncher.sshServerAddress(in: "CLACK-SSH-CONNECTION \r\n"), "SSH_CONNECTION unset")
        XCTAssertNil(PTYScrapeLauncher.sshServerAddress(in: "MOSH CONNECT 60001 QZBB1LsUSok0qYnqUKaA0w\n"))
    }

    func testCanonicalAddresses() {
        XCTAssertEqual(PeerAddress.canonical("192.0.2.10"), "192.0.2.10")
        XCTAssertEqual(PeerAddress.canonical("::ffff:192.0.2.10"), "192.0.2.10", "v4-mapped")
        XCTAssertEqual(PeerAddress.canonical("2001:DB8:0:0::2"), "2001:db8::2")
        XCTAssertEqual(PeerAddress.canonical("[2001:db8::2]"), "2001:db8::2")
        XCTAssertEqual(PeerAddress.canonical("fe80::1%en0"), "fe80::1%en0")
        XCTAssertNil(PeerAddress.canonical("host.example"))
        XCTAssertNil(PeerAddress.canonical(""))
    }

    func testTrustOnlyAddressesTheHostnameResolvesTo() async {
        let resolver: @Sendable (String) async -> [String] = { name in
            name == "box.example" ? ["2001:db8::2", "192.0.2.10"] : []
        }
        var trusted = await PeerAddress.trusted("192.0.2.10", for: "box.example", resolve: resolver)
        XCTAssertEqual(trusted, "192.0.2.10")
        trusted = await PeerAddress.trusted("::ffff:192.0.2.10", for: "box.example", resolve: resolver)
        XCTAssertEqual(trusted, "192.0.2.10")
        trusted = await PeerAddress.trusted("2001:db8:0::2", for: "box.example", resolve: resolver)
        XCTAssertEqual(trusted, "2001:db8::2")
        // Behind NAT: SSH_CONNECTION shows the server's private address. Not trusted.
        trusted = await PeerAddress.trusted("10.0.0.5", for: "box.example", resolve: resolver)
        XCTAssertNil(trusted)
        // The hostname is itself a literal.
        trusted = await PeerAddress.trusted("192.0.2.10", for: "192.0.2.10", resolve: resolver)
        XCTAssertEqual(trusted, "192.0.2.10")
        trusted = await PeerAddress.trusted("192.0.2.11", for: "192.0.2.10", resolve: resolver)
        XCTAssertNil(trusted)
        trusted = await PeerAddress.trusted("garbage", for: "box.example", resolve: resolver)
        XCTAssertNil(trusted)
    }

    func testRealResolverFindsLocalhost() async {
        let addresses = await PeerAddress.resolve("localhost")
        XCTAssertTrue(addresses.contains("127.0.0.1") || addresses.contains("::1"), "\(addresses)")
    }

    /// The launcher is a seam: an exec-style launcher that reports the TCP peer address
    /// plugs in without touching anything else.
    func testBootstrapUsesTheLaunchersPeerAddress() async throws {
        struct FakeExec: MoshServerLauncher {
            func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply {
                XCTAssertTrue(request.command.contains("mosh-server new"))
                return MoshLaunchReply(output: "MOSH CONNECT 60007 QZBB1LsUSok0qYnqUKaA0w\n[mosh-server detached, pid = 42]\n",
                                       sshServerAddress: "127.0.0.1")
            }
        }
        let host = HostProfile(name: "t", hostname: "localhost", username: "u", auth: .password)
        let info = try await MoshBootstrap.run(host: host, credential: .password("x"), size: TerminalSize(cols: 80, rows: 24),
                                               knownHostKey: nil, validateHostKey: { _, _ in true },
                                               options: .default, launcher: FakeExec())
        XCTAssertEqual(info.port, 60007)
        XCTAssertEqual(info.serverPID, 42)
        XCTAssertEqual(info.peerAddress, "127.0.0.1")
    }

    func testBootstrapFailureHidesTheMarker() async {
        struct Broken: MoshServerLauncher {
            func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply {
                MoshLaunchReply(output: "CLACK-SSH-CONNECTION 1.2.3.4 5 6.7.8.9 22\r\nmosh-server: command not found\r\n", sshServerAddress: "6.7.8.9")
            }
        }
        let host = HostProfile(name: "t", hostname: "localhost", username: "u", auth: .password)
        do {
            _ = try await MoshBootstrap.run(host: host, credential: .password("x"), size: TerminalSize(cols: 80, rows: 24),
                                            knownHostKey: nil, validateHostKey: { _, _ in true }, options: .default, launcher: Broken())
            XCTFail("expected failure")
        } catch let TransportError.connectFailed(message) {
            XCTAssertTrue(message.contains("command not found"), message)
            XCTAssertFalse(message.contains("CLACK-SSH-CONNECTION"), message)
        } catch {
            XCTFail("\(error)")
        }
    }
}
