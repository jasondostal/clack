import Foundation

/// A saved server. Secrets are NOT in here: passwords and private keys live in the
/// Keychain (app) or come from a file/env (CLI), referenced by id.
public struct HostProfile: Identifiable, Equatable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var auth: AuthMethod
    /// Command to run instead of a login shell, e.g. "tmux new -A -s main". nil = shell.
    public var startupCommand: String?

    public init(
        id: UUID = UUID(), name: String, hostname: String, port: Int = 22,
        username: String, auth: AuthMethod, startupCommand: String? = nil
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
        self.startupCommand = startupCommand
    }
}

public enum AuthMethod: Equatable, Sendable, Codable {
    case password
    /// A private key held by the credential store under this id.
    case key(id: UUID)
}

/// The secret material for one connection attempt, resolved by the caller.
public enum Credential: Sendable {
    case password(String)
    /// OpenSSH-format private key text ("-----BEGIN OPENSSH PRIVATE KEY-----"), plus
    /// its passphrase if it is encrypted.
    case privateKey(openSSH: String, passphrase: String?)
}

/// What the server presented, for trust-on-first-use.
public struct HostKey: Equatable, Sendable, Codable {
    /// e.g. "ssh-ed25519"
    public var algorithm: String
    /// "SHA256:..." exactly as `ssh-keygen -lf` prints it.
    public var fingerprint: String

    public init(algorithm: String, fingerprint: String) {
        self.algorithm = algorithm
        self.fingerprint = fingerprint
    }
}

/// Decides whether to trust a server. `known` is what we stored for this
/// host:port last time (nil = never seen). Return true to proceed.
public typealias HostKeyValidator = @Sendable (_ presented: HostKey, _ known: HostKey?) async -> Bool
