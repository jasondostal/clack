#if DEBUG
import Foundation
import ClackTransport
import CryptoKit

/// Debug-build launch-argument seeding (see `LaunchOptions`). Nothing here ships
/// in a release build, and nothing here contains real host details: those are
/// passed in at launch time.
@MainActor
enum DebugSeeding {
    static func apply(to hosts: HostStore, activity: HostActivityStore) async {
        if LaunchOptions.sampleHosts, hosts.hosts.isEmpty {
            let samples = [
                HostProfile(name: "build box", hostname: "build.example.net", username: "deploy", auth: .password,
                            startupCommand: "tmux new -A -s main", carrier: .mosh),
                HostProfile(name: "nas", hostname: "nas.local", port: 2222, username: "admin", auth: .password),
                HostProfile(name: "router", hostname: "10.0.0.1", username: "root", auth: .password),
                HostProfile(name: "pi", hostname: "raspberrypi.local", username: "pi", auth: .password),
            ]
            for host in samples { try? hosts.save(host) }
            // Reached through "build box" as its jump host, with a port forward.
            let grafana = HostProfile(name: "grafana", hostname: "metrics.internal", username: "ops", auth: .password,
                                      jumpHostID: samples[0].id,
                                      forwards: [PortForward(localPort: 3000, destinationHost: "localhost", destinationPort: 3000,
                                                             label: "grafana")])
            try? hosts.save(grafana)
            // Last-connected times for the cards: minutes, a day, days, never.
            let now = Date()
            for (host, ago) in zip(samples, [4.0 * 60, 26 * 3600, nil, 5 * 86400] as [TimeInterval?]) {
                if let ago { activity.markConnected(host.id, at: now.addingTimeInterval(-ago)) }
            }
        }
        if LaunchOptions.sampleHosts, KnownHostsStore.shared.isEmpty {
            let samples: [(String, Int, HostKey)] = [
                ("build.example.net", 22, HostKey(algorithm: "ssh-ed25519",
                                                  fingerprint: "SHA256:k3Yq0vXbP2mWn8Hc5rTzJ1aLd7Gf4eUi9oNsQw6BxEo")),
                ("nas.local", 2222, HostKey(algorithm: "ecdsa-sha2-nistp256",
                                            fingerprint: "SHA256:Zp4nR8tVw2Lc6Hy0Qm3Kd9Js5Fa1Xg7Bu4Ei8Oo2TrM")),
                ("10.0.0.1", 22, HostKey(algorithm: "ssh-ed25519",
                                         fingerprint: "SHA256:Qe7Rt2Yu8Io4Pa1Sd6Fg3Hj9Kl5Zx0Cv2Bn7Mm4Wq8E")),
                ("fd00::1", 2200, HostKey(algorithm: "ssh-ed25519",
                                          fingerprint: "SHA256:Lm3Nb8Vc2Xz6Aq9Ws4Ed1Rf7Tg5Yh0Uj3Ik8Ol2Pp6Q")),
            ]
            for (hostname, port, key) in samples {
                try? KnownHostsStore.shared.trust(key, hostname: hostname, port: port)
            }
        }

        if LaunchOptions.sampleKeys {
            await seedSampleKeys(into: hosts)
        }

        // Several hosts: specs separated by ";" (all with the same debug key).
        for spec in (LaunchOptions.seedHost ?? "").split(separator: ";") {
            await seedHost(String(spec), into: hosts)
        }
        ForwardingSeeding.apply(to: hosts)
        HostsSeeding.apply(to: hosts, activity: activity)
        AgentLaunchOptions.seed(hosts)
    }

    /// Example keys for the keys screens: placeholder text in the OpenSSH armour, never
    /// real key material. Two carry a clear header with a made-up public half (an
    /// Ed25519 point and a 4096-bit RSA "modulus" from a hash, with no private key
    /// behind them) so their type and public key line show; the private section is
    /// filler. "build box" and "pi" are pointed at the first, so its "used by" line and
    /// delete warning show.
    private static func seedSampleKeys(into hosts: HostStore) async {
        let store = CredentialStore.shared
        var keys = (try? await store.listKeys()) ?? []
        let placeholder = "-----BEGIN OPENSSH PRIVATE KEY-----\nc2FtcGxlIGtleSBmb3Igc2NyZWVuc2hvdHMsIG5vdCBhIGtleQ==\n-----END OPENSSH PRIVATE KEY-----"
        let samples = [("laptop ed25519", placeholderKey(type: "ssh-ed25519")),
                       ("work laptop", placeholder),
                       ("backup rsa 4096", placeholderKey(type: "ssh-rsa"))]
        for (name, text) in samples where !keys.contains(where: { $0.name == name }) {
            if let key = try? await store.importKey(name: name, openSSH: text, passphrase: nil) {
                keys.append(key)
            }
        }
        guard let laptop = keys.first(where: { $0.name == "laptop ed25519" }) else { return }
        for name in ["build box", "pi"] {
            guard var host = hosts.host(matching: name) else { continue }
            host.auth = .key(id: laptop.id)
            try? hosts.save(host)
        }
    }

    /// An openssh-key-v1 file whose clear header holds a made-up public key of `type`
    /// (bytes from SHA-512 of a fixed string: no private key exists for it) and whose
    /// private section is filler. Enough for the key list's type and the public key line.
    private static func placeholderKey(type: String) -> String {
        func string(_ bytes: [UInt8]) -> [UInt8] {
            let n = UInt32(bytes.count)
            return [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] + bytes
        }
        func filler(_ count: Int) -> [UInt8] {
            var out: [UInt8] = []
            var seed = Array("clack screenshot placeholder, not a key".utf8)
            while out.count < count {
                seed = Array(SHA512.hash(data: seed))
                out += seed
            }
            return Array(out.prefix(count))
        }
        var blob = string(Array(type.utf8))
        if type == "ssh-rsa" {
            var modulus = filler(512)
            modulus[0] |= 0x80
            modulus[511] |= 1
            blob += string([0x01, 0x00, 0x01]) + string([0] + modulus)
        } else {
            blob += string(filler(32))
        }
        var file = Array("openssh-key-v1".utf8) + [0]
        file += string(Array("none".utf8)) + string(Array("none".utf8)) + string([]) + [0, 0, 0, 1]
        file += string(blob) + string(Array(repeating: 0, count: 16))
        let body = Data(file).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----"
    }

    /// `name,hostname,port,user[,ssh|mosh|rex]`, key text from CLACK_DEBUG_KEY.
    private static func seedHost(_ spec: String, into hosts: HostStore) async {
        let parts = spec.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 || parts.count == 5, let port = Int(parts[2]) else {
            NSLog("Clack: -debugSeedHost wants name,hostname,port,user[,ssh|mosh|rex]")
            return
        }
        var carrier = Carrier.ssh
        if parts.count == 5 {
            guard let parsed = Carrier(rawValue: parts[4].lowercased()) else {
                NSLog("Clack: -debugSeedHost carrier must be ssh, mosh or rex")
                return
            }
            carrier = parsed
        }
        guard let keyText = LaunchOptions.seedKey else {
            NSLog("Clack: -debugSeedHost needs the key text in CLACK_DEBUG_KEY")
            return
        }
        do {
            let existing = hosts.host(matching: parts[0])
            if case .key(let oldKey)? = existing?.auth {
                try await CredentialStore.shared.deleteKey(id: oldKey)
            }
            let key = try await CredentialStore.shared.importKey(name: parts[0] + " (debug)", openSSH: keyText,
                                                                passphrase: LaunchOptions.seedKeyPassphrase)
            var host = existing ?? HostProfile(name: parts[0], hostname: parts[1], username: parts[3], auth: .key(id: key.id))
            host.hostname = parts[1]
            host.port = port
            host.username = parts[3]
            host.auth = .key(id: key.id)
            host.carrier = carrier
            try hosts.save(host)
        } catch {
            NSLog("Clack: -debugSeedHost failed: %@", "\(error)")
        }
    }
}
#endif
