// Starting mosh-server over SSH and reading back where to connect.
//
// Protocol facts relied on:
// - `mosh-server new [-s] [-c COLORS] [-l NAME=VALUE]... [-- command args...]` starts a
//   detached server and prints `MOSH CONNECT <udp-port> <22-char base64 key>` on its own
//   line on stdout, then forks; the parent exits, which ends the SSH session.
//   `-s` binds to the address the SSH connection came in on (SSH_CONNECTION);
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
//
// The SSH leg uses SSHTransport's PTY session with the server command as the startup
// command, and scrapes the output. A non-PTY exec channel would be cleaner (separate
// stdout/stderr, an exit status, no CR/LF mangling); see the report.

import Foundation
import SpliceSSH
import SpliceTransport

public struct MoshConnectInfo: Equatable, Sendable {
    public var port: UInt16
    public var key: String
    /// Process id of the detached server, when it reported one.
    public var serverPID: Int?
}

/// How to start the server. The public `connect` uses `.default`.
struct MoshServerOptions: Sendable {
    var serverPath = "mosh-server"
    /// Exported as MOSH_SERVER_NETWORK_TMOUT. 0 = do not set it.
    var networkTimeoutSeconds = 7 * 24 * 3600
    var locale = "LANG=C.UTF-8"
    var colors = 256
    var bindToSSHAddress = true

    static let `default` = MoshServerOptions()
}

enum MoshBootstrap {
    /// The command line run over SSH (by the remote login shell).
    static func command(options: MoshServerOptions, startupCommand: String?) -> String {
        var words: [String] = []
        if options.networkTimeoutSeconds > 0 {
            words.append("MOSH_SERVER_NETWORK_TMOUT=\(options.networkTimeoutSeconds)")
        }
        words.append(shellQuote(options.serverPath))
        words.append("new")
        if options.bindToSSHAddress { words.append("-s") }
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
        return MoshConnectInfo(port: port, key: String(fields[3]), serverPID: nil)
    }

    /// Runs the server command over SSH and returns where to connect.
    static func run(
        host: HostProfile, credential: Credential, size: TerminalSize,
        knownHostKey: HostKey?, validateHostKey: @escaping HostKeyValidator,
        options: MoshServerOptions, timeout: Double = 30
    ) async throws -> MoshConnectInfo {
        var profile = host
        profile.startupCommand = command(options: options, startupCommand: host.startupCommand)
        let ssh = try await SSHTransport.connect(
            host: profile, credential: credential, size: size,
            knownHostKey: knownHostKey, validateHostKey: validateHostKey
        )
        let collected = OutputCollector()
        let reader = Task {
            for await event in ssh.events {
                if case .output(let data) = event { collected.append(data) }
            }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await ssh.close()
        }
        await reader.value
        timer.cancel()
        await ssh.close()

        let text = collected.text
        guard let info = parse(text) else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.isEmpty ? "no output" : String(trimmed.suffix(300))
            throw TransportError.connectFailed("mosh-server did not start (\(detail)).")
        }
        return info
    }
}

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) { lock.withLock { data.append(more) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
