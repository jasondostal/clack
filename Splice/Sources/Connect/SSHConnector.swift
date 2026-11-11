import Foundation
import SpliceSSH
import SpliceTransport

extension KnownHostsStore {
    static let shared = KnownHostsStore()
}

/// Turns a saved host into a live SSH transport: resolves the credential from the
/// Keychain, looks up the trusted host key, and wires trust-on-first-use to the
/// prompt UI. The only place in the app that names SSH types.
struct SSHConnector {
    var credentials: CredentialStore = .shared
    var knownHosts: KnownHostsStore = .shared
    let prompter: HostKeyPrompter
    /// Debug only: accept never-seen keys without asking (never a CHANGED key).
    var autoTrustNewKeys = false

    func connect(_ host: HostProfile, size: TerminalSize) async throws -> any TerminalTransport {
        let credential = try await credentials.credential(for: host)
        let known = knownHosts.key(hostname: host.hostname, port: host.port)
        let endpoint = HostKeyTrust.endpoint(hostname: host.hostname, port: host.port)
        let knownHosts = self.knownHosts
        let prompter = self.prompter
        let autoTrustNewKeys = self.autoTrustNewKeys

        return try await SSHTransport.connect(
            host: host,
            credential: credential,
            size: size,
            knownHostKey: known,
            validateHostKey: { presented, known in
                await HostKeyTrust.validate(
                    presented: presented,
                    known: known,
                    endpoint: endpoint,
                    ask: { request in
                        if autoTrustNewKeys && !request.isChange { return true }
                        return await prompter.ask(request)
                    },
                    remember: { key in
                        do {
                            try knownHosts.trust(key, hostname: host.hostname, port: host.port)
                        } catch {
                            NSLog("Splice: could not save known host %@: %@", endpoint, "\(error)")
                        }
                    })
            })
    }
}
