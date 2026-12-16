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
    /// Another saved host to reach this one through (OpenSSH's ProxyJump): SSH to that
    /// host first, then this host's SSH runs inside a `direct-tcpip` channel it opens.
    /// By id, so a rename doesn't break it; nil = connect directly. See `JumpRoute`.
    public var jumpHostID: UUID?
    /// Port forwards that run while an SSH connection to this host is up (not over
    /// mosh: no SSH connection stays open).
    public var forwards: [PortForward]
    /// The group the host is listed under ("work", "homelab"); nil = ungrouped.
    public var group: String?
    /// SSH agent forwarding to this host: off unless turned on here (see `AgentForwarding`).
    public var agentForwarding: AgentForwarding

    public init(
        id: UUID = UUID(), name: String, hostname: String, port: Int = 22,
        username: String, auth: AuthMethod, startupCommand: String? = nil,
        carrier: Carrier = .ssh, jumpHostID: UUID? = nil, forwards: [PortForward] = [],
        group: String? = nil,
        agentForwarding: AgentForwarding = .off
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
        self.startupCommand = startupCommand
        self.carrier = carrier
        self.jumpHostID = jumpHostID
        self.forwards = forwards
        self.group = group
        self.agentForwarding = agentForwarding
    }

    /// The name shown for this host: its name, or the hostname when it has none.
    public var displayName: String { name.isEmpty ? hostname : name }

    private enum CodingKeys: String, CodingKey {
        case id, name, hostname, port, username, auth, startupCommand, carrier, jumpHostID, forwards, group
        case agentForwarding
    }

    // Hosts saved before `carrier` existed decode as plain SSH; before jump hosts and
    // forwards, as direct with none; before groups, as ungrouped. A forward this build
    // can't read (a kind from a newer one) is dropped rather than failing the whole host.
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
        jumpHostID = try c.decodeIfPresent(UUID.self, forKey: .jumpHostID)
        forwards = (try c.decodeIfPresent([Lossy<PortForward>].self, forKey: .forwards) ?? []).compactMap(\.value)
        group = try c.decodeIfPresent(String.self, forKey: .group)
        // Before agent forwarding: off. One that doesn't read is off too (the safe reading).
        agentForwarding = (try? c.decodeIfPresent(AgentForwarding.self, forKey: .agentForwarding)) ?? .off
    }

    // A host without a jump host, forwards or a group encodes exactly as before they existed.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(hostname, forKey: .hostname)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encode(auth, forKey: .auth)
        try c.encodeIfPresent(startupCommand, forKey: .startupCommand)
        try c.encode(carrier, forKey: .carrier)
        try c.encodeIfPresent(jumpHostID, forKey: .jumpHostID)
        if !forwards.isEmpty { try c.encode(forwards, forKey: .forwards) }
        try c.encodeIfPresent(group, forKey: .group)
        // A host that never had agent forwarding set encodes exactly as before it existed.
        if agentForwarding != .off { try c.encode(agentForwarding, forKey: .agentForwarding) }
    }
}

/// Decodes one element, or nil if it doesn't decode (instead of failing the array).
private struct Lossy<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// One port forward of a host, applied while an SSH connection to it is up.
///
/// - `.local` (ssh -L): Clack listens on 127.0.0.1:`localPort` and relays each
///   connection through the server to `destinationHost`:`destinationPort` (as the
///   server resolves and reaches it).
/// - `.dynamic` (ssh -D): a SOCKS5 proxy on 127.0.0.1:`localPort`; each client names
///   its own destination. `destinationHost` / `destinationPort` are unused.
///
/// Always loopback: nothing else on the network can use a forward.
public struct PortForward: Identifiable, Equatable, Hashable, Sendable, Codable {
    public enum Kind: String, Equatable, Hashable, Sendable, Codable, CaseIterable {
        case local
        case dynamic
    }

    public var id: UUID
    public var kind: Kind
    public var localPort: Int
    public var destinationHost: String
    public var destinationPort: Int
    /// What it is for ("grafana"); nil = none.
    public var label: String?

    public init(id: UUID = UUID(), kind: Kind = .local, localPort: Int, destinationHost: String = "",
                destinationPort: Int = 0, label: String? = nil) {
        self.id = id
        self.kind = kind
        self.localPort = localPort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
        self.label = label
    }

    /// "8080 → localhost:80", "1080 → SOCKS proxy".
    public var summary: String {
        switch kind {
        case .local:
            let host = destinationHost.contains(":") ? "[\(destinationHost)]" : destinationHost
            return "\(localPort) \u{2192} \(host):\(destinationPort)"
        case .dynamic:
            return "\(localPort) \u{2192} SOCKS proxy"
        }
    }
}

public enum Carrier: String, Equatable, Sendable, Codable, CaseIterable {
    /// The terminal runs over the SSH connection itself.
    case ssh
    /// SSH logs in and starts mosh-server; the terminal then runs over mosh (UDP),
    /// which survives sleep and network changes. Needs mosh installed on the server.
    case mosh
    /// Attach to a persistent Rex terminal through SSH.
    case rex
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
