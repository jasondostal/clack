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
    /// How the session is carried once logged in. Login is always SSH.
    public var carrier: Carrier

    public init(
        id: UUID = UUID(), name: String, hostname: String, port: Int = 22,
        username: String, auth: AuthMethod, startupCommand: String? = nil,
        carrier: Carrier = .ssh
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
        self.startupCommand = startupCommand
        self.carrier = carrier
    }

    // Hosts saved before `carrier` existed decode as plain SSH.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        hostname = try c.decode(String.self, forKey: .hostname)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        auth = try c.decode(AuthMethod.self, forKey: .auth)
        startupCommand = try c.decodeIfPresent(String.self, forKey: .startupCommand)
        carrier = try c.decodeIfPresent(Carrier.self, forKey: .carrier) ?? .ssh
    }
}

public enum Carrier: String, Equatable, Sendable, Codable, CaseIterable {
    /// The terminal runs over the SSH connection itself.
    case ssh
    /// SSH logs in and starts mosh-server; the terminal then runs over mosh (UDP),
    /// which survives sleep and network changes. Needs mosh installed on the server.
    case mosh
}

public enum AuthMethod: Equatable, Sendable, Codable {
    case password
    /// A private key held by the credential store under this id.
    case key(id: UUID)
}

/// The secret material for one connection attempt, resolved by the caller.
public enum Credential: Sendable {
    case password(String)
    /// Private key text, plus its passphrase if it is encrypted: OpenSSH format
    /// ("-----BEGIN OPENSSH PRIVATE KEY-----"; Ed25519, ECDSA or RSA), or an RSA key in
    /// PEM / PKCS#8 form.
    case privateKey(openSSH: String, passphrase: String?)
    /// A private key held as an object instead of text: a Secure Enclave key, whose
    /// private half can't be read out at all (or a software stand-in for one in tests).
    case signingKey(any SigningKey)
}

/// A private key the caller already holds as a live key object. Opaque to the
/// contract: the transport that made it knows how to sign with it (ClackSSH's
/// `SSHSigningKey`); any other conformance is refused at connect time.
public protocol SigningKey: Sendable {
    /// SSH public key algorithm, e.g. "ecdsa-sha2-nistp256".
    var algorithm: String { get }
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
