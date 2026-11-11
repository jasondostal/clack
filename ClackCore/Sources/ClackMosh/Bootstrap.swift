// Starting mosh-server over SSH and reading back where to connect.
//
// Protocol facts relied on:
// - `mosh-server new [-s] [-p PORT[:HIGH]] [-c COLORS] [-l NAME=VALUE]... [-- command
//   args...]` starts a detached server and prints `MOSH CONNECT <udp-port> <22-char
//   base64 key>` on its own line on stdout, then forks; the parent exits, which ends the
//   SSH session.
//   `-s` binds to the address the SSH connection came in on (SSH_CONNECTION);
//   `-p PORT` or `-p LOW:HIGH` makes it bind a UDP port from that range (a range may
//   not start at 0); without it the server picks from 60001..60999;
//   `-c 256` makes the server set TERM=xterm-256color for the session;
//   `-l LANG=...` sets locale variables (the server refuses to run without a UTF-8
//   locale). Without a command it runs the user's login shell.
// - The server also prints `[mosh-server detached, pid = N]` on stderr.
// - When run on a PTY the server prints a blank line first, and the PTY turns "\n" into
//   "\r\n"; parsing must tolerate both.
// - The server sizes its initial screen from its stdin terminal if it has one (else
//   80x24); the client's first message is a resize anyway.
// - MOSH_SERVER_NETWORK_TMOUT=<seconds> in the server's environment makes it exit after
//   that long without hearing from the client. With no client at all it gives up after
//   60 seconds regardless.
// - sshd sets SSH_CONNECTION="client_ip client_port server_ip server_port" in every
//   session; server_ip is the address the SSH connection came in on (the one `-s`
//   binds to; the reference client's "remote" IP mode sends UDP to it). Behind NAT or a
//   port forward it is the server's private address, so we only trust it when it is
//   the hostname itself or one of the addresses the hostname resolves to, and fall back
//   to the hostname otherwise.
//
// The SSH leg is behind `MoshServerLauncher`. Today's launcher runs the command in
// SSHTransport's PTY session and scrapes the output, printing SSH_CONNECTION first so we
// learn which address the login reached. When ClackSSH has an exec API that returns
// stdout and the TCP peer address, a launcher built on it replaces this one
// (`MoshBootstrap.launcher`): it returns the peer address it actually connected to as
// `sshServerAddress` and the command's stdout as `output`. Nothing else changes.

import Foundation
import ClackSSH
import ClackTransport

public struct MoshConnectInfo: Equatable, Sendable {
    public var port: UInt16
    public var key: String
    /// Process id of the detached server, when it reported one.
    public var serverPID: Int?
    /// The address to send UDP to: the one the SSH login reached, when known and
    /// trusted (an IP literal); nil = use the hostname.
    public var peerAddress: String?
}

/// How to start the server. The public `connect` uses `.default`.
struct MoshServerOptions: Sendable {
    var serverPath = "mosh-server"
    /// Exported as MOSH_SERVER_NETWORK_TMOUT. 0 = do not set it.
    var networkTimeoutSeconds = 7 * 24 * 3600
    var locale = "LANG=C.UTF-8"
    var colors = 256
    var bindToSSHAddress = true
    /// `-p`: the UDP port or range the server may bind. nil = the server's default.
    var udpPorts: ClosedRange<UInt16>?

    static let `default` = MoshServerOptions()
}

/// What a launcher needs to run one command on the server.
struct MoshLaunchRequest: Sendable {
    var host: HostProfile
    var credential: Credential
    var size: TerminalSize
    var knownHostKey: HostKey?
    var validateHostKey: HostKeyValidator
    /// A command line for the remote login shell.
    var command: String
    var timeout: Double
    /// Run the SSH leg through this jump host (nil = `SSHJumpHost.current`, usually direct).
    var jumpHost: SSHJumpHost? = nil

    /// The SSH options for the leg: the defaults, through `jumpHost` if set.
    var sshOptions: SSHOptions {
        var options = SSHOptions.default
        options.jumpHost = jumpHost
        return options
    }
}

struct MoshLaunchReply: Sendable {
    /// What the command printed (stdout; stderr too if the launcher merges them).
    var output: String
    /// The server-side address of the SSH connection, if the launcher knows it.
    var sshServerAddress: String?
}

/// Runs the mosh-server command over SSH.
protocol MoshServerLauncher: Sendable {
    func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply
}

/// Today's launcher: a PTY session whose output is scraped (see the header).
struct PTYScrapeLauncher: MoshServerLauncher {
    static let marker = "CLACK-SSH-CONNECTION"

    static func command(wrapping command: String) -> String {
        "printf '\(marker) %s\\n' \"$SSH_CONNECTION\"; " + command
    }

    func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply {
        var profile = request.host
        profile.startupCommand = Self.command(wrapping: request.command)
        let ssh = try await SSHTransport.connect(
            host: profile, credential: request.credential, size: request.size,
            knownHostKey: request.knownHostKey, validateHostKey: request.validateHostKey,
            options: request.sshOptions
        )
        let collected = OutputCollector()
        let reader = Task {
            for await event in ssh.events {
                if case .output(let data) = event { collected.append(data) }
            }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(request.timeout * 1_000_000_000))
            await ssh.close()
        }
        await reader.value
        timer.cancel()
        await ssh.close()
        let text = collected.text
        return MoshLaunchReply(output: text, sshServerAddress: Self.sshServerAddress(in: text))
    }

    /// server_ip from our marker line, if present.
    static func sshServerAddress(in output: String) -> String? {
        for raw in output.split(whereSeparator: \.isNewline) {
            let fields = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true)
            if fields.count == 5, fields[0] == marker { return String(fields[3]) }
        }
        return nil
    }
}

/// Runs the command without a terminal through ClackSSH's exec API: clean stdout, and
/// the address the TCP connection really reached (no scraping of $SSH_CONNECTION).
/// mosh-server then starts at its default size and the client's first resize fixes it.
struct ExecLauncher: MoshServerLauncher {
    func launch(_ request: MoshLaunchRequest) async throws -> MoshLaunchReply {
        let result = try await SSHCommand.run(
            host: request.host, credential: request.credential,
            knownHostKey: request.knownHostKey, validateHostKey: request.validateHostKey,
            command: request.command, timeout: request.timeout, options: request.sshOptions
        )
        let text = String(decoding: result.stdout, as: UTF8.self)
            + "\n" + String(decoding: result.stderr, as: UTF8.self)
        return MoshLaunchReply(output: text, sshServerAddress: result.remoteAddress)
    }
}

enum MoshBootstrap {
    /// The launcher `run` uses unless told otherwise.
    static let launcher: MoshServerLauncher = ExecLauncher()

    /// The command line run over SSH (by the remote login shell).
    static func command(options: MoshServerOptions, startupCommand: String?) -> String {
        var words: [String] = []
        if options.networkTimeoutSeconds > 0 {
            words.append("MOSH_SERVER_NETWORK_TMOUT=\(options.networkTimeoutSeconds)")
        }
        words.append(shellQuote(options.serverPath))
        words.append("new")
        if options.bindToSSHAddress { words.append("-s") }
        if let ports = options.udpPorts {
            words += ["-p", ports.lowerBound == ports.upperBound ? "\(ports.lowerBound)" : "\(ports.lowerBound):\(ports.upperBound)"]
        }
        words += ["-c", "\(options.colors)", "-l", shellQuote(options.locale)]
        if let startupCommand, !startupCommand.isEmpty {
            words += ["--", "/bin/sh", "-c", shellQuote(startupCommand)]
        }
        return words.joined(separator: " ")
    }

    /// POSIX single-quote quoting.
    static func shellQuote(_ text: String) -> String {
        if !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./=:,+@%".contains($0)) }) {
            return text
        }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Finds the connect line in the server's output. Nil if there is none.
    static func parse(_ output: String) -> MoshConnectInfo? {
        var info: MoshConnectInfo?
        var pid: Int?
        let lines = output.split(whereSeparator: \.isNewline)
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if info == nil, let found = parseConnectLine(line) {
                info = found
            } else if pid == nil, line.hasPrefix("[mosh-server detached, pid = "), line.hasSuffix("]") {
                pid = Int(line.dropFirst("[mosh-server detached, pid = ".count).dropLast())
            }
        }
        info?.serverPID = pid
        return info
    }

    private static func parseConnectLine(_ line: String) -> MoshConnectInfo? {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count == 4, fields[0] == "MOSH", fields[1] == "CONNECT",
              fields[2].allSatisfy(\.isASCII), let port = UInt16(fields[2]), port > 0,
              MoshKey(printable: String(fields[3])) != nil
        else { return nil }
        return MoshConnectInfo(port: port, key: String(fields[3]), serverPID: nil, peerAddress: nil)
    }

    /// Runs the server command over SSH and returns where to connect.
    static func run(
        host: HostProfile, credential: Credential, size: TerminalSize,
        knownHostKey: HostKey?, validateHostKey: @escaping HostKeyValidator,
        options: MoshServerOptions, timeout: Double = 30, launcher: MoshServerLauncher = MoshBootstrap.launcher,
        jumpHost: SSHJumpHost? = nil
    ) async throws -> MoshConnectInfo {
        let request = MoshLaunchRequest(
            host: host, credential: credential, size: size, knownHostKey: knownHostKey,
            validateHostKey: validateHostKey,
            command: command(options: options, startupCommand: host.startupCommand), timeout: timeout,
            jumpHost: jumpHost
        )
        let reply = try await launcher.launch(request)
        guard var info = parse(reply.output) else {
            let lines = reply.output.split(whereSeparator: \.isNewline).filter { !$0.contains(PTYScrapeLauncher.marker) }
            let trimmed = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.isEmpty ? "no output" : String(trimmed.suffix(300))
            throw TransportError.connectFailed("mosh-server did not start (\(detail)).")
        }
        if let address = reply.sshServerAddress {
            info.peerAddress = await PeerAddress.trusted(address, for: host.hostname)
        }
        return info
    }
}

/// Decides whether the SSH connection's server-side address is one we can send to.
enum PeerAddress {
    /// Canonical numeric form of an IP literal ("::ffff:a.b.c.d" becomes "a.b.c.d"; an
    /// IPv6 zone is kept), or nil if it is not one.
    static func canonical(_ text: String) -> String? {
        var literal = text
        if literal.hasPrefix("[") && literal.hasSuffix("]") { literal = String(literal.dropFirst().dropLast()) }
        if let v4 = canonicalV4(literal) { return v4 }
        var zone = ""
        var address = literal
        if let percent = literal.firstIndex(of: "%") {
            zone = String(literal[percent...])
            address = String(literal[..<percent])
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let text = String(cString: buffer)
        if text.lowercased().hasPrefix("::ffff:"), let mapped = canonicalV4(String(text.dropFirst(7))) { return mapped }
        return text + zone
    }

    private static func canonicalV4(_ text: String) -> String? {
        var v4 = in_addr()
        guard inet_pton(AF_INET, text, &v4) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    /// `address` (canonicalised) if it is the hostname itself or one of its resolved
    /// addresses; nil otherwise.
    static func trusted(_ address: String, for hostname: String,
                        resolve: @Sendable (String) async -> [String] = PeerAddress.resolve) async -> String? {
        guard let wanted = canonical(address) else { return nil }
        if let literal = canonical(hostname) { return literal == wanted ? wanted : nil }
        let resolved = await resolve(hostname).compactMap(canonical)
        return resolved.contains(wanted) ? wanted : nil
    }

    /// All addresses `hostname` resolves to (blocking getaddrinfo, off the caller's thread).
    @Sendable static func resolve(_ hostname: String) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_DGRAM
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(hostname, nil, &hints, &result) == 0, let first = result else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(first) }
                var out: [String] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let info = cursor {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        out.append(String(cString: host))
                    }
                    cursor = info.pointee.ai_next
                }
                continuation.resume(returning: out)
            }
        }
    }
}

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) { lock.withLock { data.append(more) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
