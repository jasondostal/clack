import ClackSFTP
import ClackSSH
import ClackTransport
import Foundation

/// What a file browser connects to.
enum FilesTarget: Equatable {
    /// A saved host. Always SSH: a mosh host's SSH settings are used, mosh is not involved.
    case host(HostProfile)
    /// The in-memory demo tree (no server).
    case demo

    var title: String {
        switch self {
        case .host(let host): return host.name.isEmpty ? host.hostname : host.name
        case .demo: return "demo"
        }
    }

    var endpoint: String {
        switch self {
        case .host(let host): return HostKeyTrust.endpoint(hostname: host.hostname, port: host.port, username: host.username)
        case .demo: return "demo@demo.example.net"
        }
    }
}

/// Opens a file session once the credential is resolved. Same shape as a carrier's
/// connect, so the sign-in loop in `HostConnector` drives it.
typealias FilesOpen = @Sendable (
    _ host: HostProfile, _ credential: Credential, _ knownHostKey: HostKey?, _ validateHostKey: @escaping HostKeyValidator
) async throws -> any RemoteFileSystem

enum FilesConnectors {
    /// SFTP over its own SSH connection (the terminal's, if any, is not shared).
    static let live: FilesOpen = { host, credential, known, validate in
        try await SFTPClient.connect(host: host, credential: credential, knownHostKey: known, validateHostKey: validate,
                                     options: SSHOptions(environment: [:]))
    }
}

/// Owns one browser's model and the prompts its sign-in may need (the same host key
/// and password/passphrase cards as a terminal connection, through `HostConnector`).
@MainActor
final class FileBrowserController: ObservableObject {
    let target: FilesTarget
    let model: FileBrowserModel
    let locate: FileBrowserModel.DirectoryLookup?
    let hostKeyPrompter = HostKeyPrompter()
    let credentialPrompter = CredentialPrompter()
    let progress = ConnectProgress()
    private var connector: HostConnector?

    /// `handoff`: opened from a live session (its typed secret, its working directory,
    /// whether the host is saved). nil from the hosts list.
    init(target: FilesTarget, handoff: FilesHandoff? = nil, locate: FileBrowserModel.DirectoryLookup? = nil,
         open: @escaping FilesOpen = FilesConnectors.live,
         credentials: (any CredentialSource)? = nil, knownHosts: KnownHostsStore = .shared) {
        self.target = target
        self.locate = locate
        let hostKeyPrompter = self.hostKeyPrompter
        let credentialPrompter = self.credentialPrompter
        let progress = self.progress
        switch target {
        case .host(let host) where !LaunchOptions.demoFiles:
            let connector = HostConnector(
                credentials: credentials ?? CredentialStore.shared,
                knownHosts: knownHosts,
                canSaveSecrets: handoff?.canSaveSecrets ?? true,
                askHostKey: { await hostKeyPrompter.ask($0) },
                askSecret: { await credentialPrompter.ask($0) })
            connector.autoTrustNewKeys = LaunchOptions.autoTrustNew
            connector.onStep = { progress.reached($0) }
            connector.reuseTypedSecret(handoff?.typedSecret)
            self.connector = connector
            model = FileBrowserModel(connect: {
                // Through the host's jump hosts, if it has any, like the terminal.
                try await connector.route(to: host) { route in
                    try await connector.signIn(host, route: route) { credential, known, validate in
                        try await open(host, credential, known, validate)
                    }
                }
            }, startPath: handoff?.startPath)
        default:
            model = FileBrowserModel(connect: {
                progress.reached(.connecting)
                try await Task.sleep(nanoseconds: 250_000_000)
                return DemoFileSystem.sample()
            }, startPath: handoff?.startPath)
        }
    }

    func close() async {
        hostKeyPrompter.answer(false)
        credentialPrompter.answer(nil)
        connector?.forgetTypedSecret()
        await model.close()
    }
}
