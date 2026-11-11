#if DEBUG
import Foundation
import SpliceTransport

/// Debug-build launch-argument seeding (see `LaunchOptions`). Nothing here ships
/// in a release build, and nothing here contains real host details: those are
/// passed in at launch time.
@MainActor
enum DebugSeeding {
    static func apply(to hosts: HostStore) async {
        if LaunchOptions.sampleHosts, hosts.hosts.isEmpty {
            let samples = [
                HostProfile(name: "build box", hostname: "build.example.net", username: "deploy", auth: .password,
                            startupCommand: "tmux new -A -s main"),
                HostProfile(name: "nas", hostname: "nas.local", port: 2222, username: "admin", auth: .password),
                HostProfile(name: "router", hostname: "10.0.0.1", username: "root", auth: .password),
                HostProfile(name: "pi", hostname: "raspberrypi.local", username: "pi", auth: .password),
            ]
            for host in samples { try? hosts.save(host) }
        }

        if let spec = LaunchOptions.seedHost {
            await seedHost(spec, into: hosts)
        }
    }

    /// `name,hostname,port,user`, key text from SPLICE_DEBUG_KEY.
    private static func seedHost(_ spec: String, into hosts: HostStore) async {
        let parts = spec.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let port = Int(parts[2]) else {
            NSLog("Splice: -debugSeedHost wants name,hostname,port,user")
            return
        }
        guard let keyText = LaunchOptions.seedKey else {
            NSLog("Splice: -debugSeedHost needs the key text in SPLICE_DEBUG_KEY")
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
            try hosts.save(host)
        } catch {
            NSLog("Splice: -debugSeedHost failed: %@", "\(error)")
        }
    }
}
#endif
