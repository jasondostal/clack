// clack-cli: a minimal interactive SSH client on top of SSHTransport, for macOS.
//
//   clack-cli user@host [-p port] [-i keyfile] [-T] [command ...]
//
// -T runs the command without a terminal (SSHCommand): stdout and stderr stay separate,
// nothing is translated, and the exit status is the command's.
//
//   clack-cli ls  [-p port] [-i keyfile] user@host [remote-dir]
//   clack-cli get [-p port] [-i keyfile] user@host remote-file [local-file]
//   clack-cli put [-p port] [-i keyfile] user@host local-file [remote-path]
//
// ls/get/put use SFTP (ClackSFTP) over the same login. Relative remote paths are
// relative to the login directory.
// Without -i it tries ~/.ssh/id_ed25519 then ~/.ssh/id_ecdsa, else asks for a password.
// Host keys are trusted on first use and remembered in ~/.config/clack/known_hosts.

import Darwin
import Foundation
import ClackSFTP
import ClackSSH
import ClackTransport

// MARK: - Arguments

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: clack-cli user@host [-p port] [-i keyfile] [-T] [command ...]
           clack-cli ls|get|put [-p port] [-i keyfile] user@host [paths ...]

    """.utf8))
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
/// ls, get or put: an SFTP operation instead of a shell.
let fileCommand: String? = args.first.flatMap { ["ls", "get", "put"].contains($0) ? $0 : nil }
if fileCommand != nil { args.removeFirst() }
var port = 22
var keyPath: String?
var noTerminal = false
var target: String?
var commandWords: [String] = []
while !args.isEmpty {
    let arg = args.removeFirst()
    if target == nil {
        switch arg {
        case "-p":
            guard let value = args.first, let parsed = Int(value) else { usage() }
            port = parsed
            args.removeFirst()
            continue
        case "-i":
            guard let value = args.first else { usage() }
            keyPath = (value as NSString).expandingTildeInPath
            args.removeFirst()
            continue
        case "-T":
            noTerminal = true
            continue
        case "-h", "--help":
            usage()
        default:
            target = arg
            continue
        }
    }
    commandWords.append(arg)
}
guard let target, let at = target.lastIndex(of: "@") else { usage() }
let user = String(target[..<at])
let hostname = String(target[target.index(after: at)...])
guard !user.isEmpty, !hostname.isEmpty else { usage() }

// MARK: - Terminal helpers

@Sendable func readLineFromTTY(prompt: String, secret: Bool) -> String? {
    if secret {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard let result = readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) else { return nil }
        return String(cString: result)
    }
    FileHandle.standardError.write(Data(prompt.utf8))
    return readLine()
}

func currentSize() -> TerminalSize {
    var ws = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 {
        return TerminalSize(cols: Int(ws.ws_col), rows: Int(ws.ws_row),
                            pixelWidth: Int(ws.ws_xpixel), pixelHeight: Int(ws.ws_ypixel))
    }
    return TerminalSize(cols: 80, rows: 24)
}

/// Raw mode for the local tty, restored on every exit path we control.
enum RawMode {
    nonisolated(unsafe) static var saved: termios?

    static func enter() {
        guard isatty(STDIN_FILENO) == 1 else { return }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return }
        saved = original
        var raw = original
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        atexit { RawMode.restore() }
        for sig in [SIGTERM, SIGHUP, SIGQUIT] {
            signal(sig) { sig in
                RawMode.restore()
                signal(sig, SIG_DFL)
                raise(sig)
            }
        }
    }

    static func restore() {
        guard var original = saved else { return }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &original)
    }
}

func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard var pointer = raw.baseAddress else { return }
        var remaining = raw.count
        while remaining > 0 {
            let n = write(fd, pointer, remaining)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            pointer += n
            remaining -= n
        }
    }
}

func fail(_ message: String) -> Never {
    RawMode.restore()
    FileHandle.standardError.write(Data("clack-cli: \(message)\n".utf8))
    exit(1)
}

func describe(_ error: Error) -> String {
    guard let error = error as? TransportError else { return "\(error)" }
    switch error {
    case .closed: return "connection closed"
    case .connectFailed(let message): return message
    case .connectionLost(let message): return "connection lost: \(message)"
    case .authFailed(let message): return "authentication failed: \(message)"
    case .hostKeyMismatch(let expected, let got):
        return "HOST KEY CHANGED (expected \(expected), got \(got)); refusing to connect"
    case .hostKeyRejected: return "host key not trusted"
    }
}

// MARK: - Known hosts (TOFU)

let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser
let knownHostsURL = home
    .appendingPathComponent(".config/clack/known_hosts")
let hostID = "[\(hostname)]:\(port)"

func loadKnownHost() -> HostKey? {
    guard let text = try? String(contentsOf: knownHostsURL, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: " ").map(String.init)
        if parts.count == 3, parts[0] == hostID {
            return HostKey(algorithm: parts[1], fingerprint: parts[2])
        }
    }
    return nil
}

@Sendable func saveKnownHost(_ key: HostKey) {
    let existing = (try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? ""
    var lines = existing.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(hostID + " ") }
    lines.append("\(hostID) \(key.algorithm) \(key.fingerprint)")
    try? FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? (lines.joined(separator: "\n") + "\n").write(to: knownHostsURL, atomically: true, encoding: .utf8)
}

let validator: HostKeyValidator = { presented, known in
    if let known, known == presented { return true }
    if let known {
        FileHandle.standardError.write(Data("""
        @@@ WARNING: THE HOST KEY FOR \(hostID) HAS CHANGED @@@
        expected: \(known.algorithm) \(known.fingerprint)
        got:      \(presented.algorithm) \(presented.fingerprint)

        """.utf8))
    } else {
        FileHandle.standardError.write(Data("The authenticity of \(hostID) can't be established.\n\(presented.algorithm) key fingerprint is \(presented.fingerprint).\n".utf8))
    }
    let answer = readLineFromTTY(prompt: "Trust this key and continue? (yes/no) ", secret: false)
    guard answer?.lowercased() == "yes" else { return false }
    saveKnownHost(presented)
    return true
}

// MARK: - Credential

func loadCredential() -> Credential {
    var candidates: [String] = []
    if let keyPath { candidates = [keyPath] } else {
        let ssh = home.appendingPathComponent(".ssh")
        candidates = ["id_ed25519", "id_ecdsa"].map { ssh.appendingPathComponent($0).path }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }
    if let path = candidates.first {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
        // Only ask for a passphrase if the key says it's encrypted.
        var passphrase: String?
        if keyIsEncrypted(text) {
            passphrase = readLineFromTTY(prompt: "Enter passphrase for \(path): ", secret: true)
        }
        return .privateKey(openSSH: text, passphrase: passphrase)
    }
    guard let password = readLineFromTTY(prompt: "\(user)@\(hostname)'s password: ", secret: true) else { exit(1) }
    return .password(password)
}

func keyIsEncrypted(_ text: String) -> Bool {
    let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
    guard let data = Data(base64Encoded: body), data.count > 19 else { return false }
    // "openssh-key-v1\0" then a uint32 length and the cipher name.
    let cipherStart = 15 + 4
    return !data[cipherStart...].starts(with: Array("none".utf8))
}

// MARK: - Run

let profile = HostProfile(
    name: hostname, hostname: hostname, port: port, username: user, auth: .password,
    startupCommand: commandWords.isEmpty ? nil : commandWords.joined(separator: " ")
)
let credential = loadCredential()

if let fileCommand {
    await runFileCommand(fileCommand, operands: commandWords)
}

/// ls / get / put over SFTP, then exit.
func runFileCommand(_ command: String, operands: [String]) async -> Never {
    var plain = profile
    plain.startupCommand = nil
    let sftp: SFTPClient
    do {
        sftp = try await SFTPClient.connect(host: plain, credential: credential, knownHostKey: loadKnownHost(),
                                            validateHostKey: validator)
    } catch {
        fail(describe(error))
    }
    func absolute(_ path: String) async throws -> String {
        path.hasPrefix("/") ? path : try await sftp.realPath(path.isEmpty ? "." : path)
    }
    let started = Date()
    @Sendable func report(_ progress: TransferProgress) {
        let total = progress.total.map { " of \($0)" } ?? ""
        FileHandle.standardError.write(Data("\r\(progress.completed)\(total) bytes".utf8))
    }
    func done(_ bytes: UInt64) {
        let seconds = max(Date().timeIntervalSince(started), 0.001)
        FileHandle.standardError.write(Data(String(format: "\r%llu bytes in %.1f s (%.1f MB/s)\n", bytes, seconds,
                                                   Double(bytes) / seconds / 1_000_000).utf8))
    }
    do {
        switch command {
        case "ls":
            guard operands.count <= 1 else { usage() }
            let directory = try await absolute(operands.first ?? ".")
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            for entry in try await sftp.list(directory).sorted(by: { $0.name < $1.name }) {
                let kind = entry.kind == .directory ? "d" : entry.kind == .symlink ? "l" : "-"
                let date = entry.modified.map { formatter.string(from: $0) } ?? "?"
                let size = entry.size.map(String.init) ?? "?"
                print("\(kind)\(entry.permissionString ?? "?????????") \(size.leftPad(12)) \(date) \(entry.name)")
            }
        case "get":
            guard (1...2).contains(operands.count) else { usage() }
            let remote = try await absolute(operands[0])
            let local = URL(fileURLWithPath: operands.count == 2 ? operands[1] : RemotePath.name(of: remote))
            done(try await sftp.download(remote, to: local, progress: report))
        default:
            guard (1...2).contains(operands.count) else { usage() }
            let local = URL(fileURLWithPath: (operands[0] as NSString).expandingTildeInPath)
            var remote = operands.count == 2 ? operands[1] : local.lastPathComponent
            remote = remote.hasPrefix("/") ? remote : RemotePath.join(try await sftp.realPath("."), remote)
            if (try? await sftp.stat(remote))?.kind == .directory {
                remote = RemotePath.join(remote, local.lastPathComponent)
            }
            done(try await sftp.upload(from: local, to: remote, progress: report))
        }
    } catch {
        await sftp.close()
        fail(describe(error))
    }
    await sftp.close()
    exit(0)
}

extension String {
    func leftPad(_ width: Int) -> String { count >= width ? self : String(repeating: " ", count: width - count) + self }
}

if noTerminal {
    guard !commandWords.isEmpty else { usage() }
    do {
        let result = try await SSHCommand.run(
            host: profile, credential: credential, knownHostKey: loadKnownHost(),
            validateHostKey: validator, command: commandWords.joined(separator: " "),
            timeout: 24 * 3600
        )
        writeAll(STDOUT_FILENO, result.stdout)
        writeAll(STDERR_FILENO, result.stderr)
        if let signal = result.exitSignal { fail("remote command killed by SIG\(signal)") }
        exit(Int32(truncatingIfNeeded: result.exitStatus ?? 255))
    } catch let timeout as SSHCommandTimedOut {
        fail(timeout.description)
    } catch {
        fail(describe(error))
    }
}

let transport: SSHTransport
do {
    transport = try await SSHTransport.connect(
        host: profile, credential: credential, size: currentSize(),
        knownHostKey: loadKnownHost(), validateHostKey: validator
    )
} catch {
    fail(describe(error))
}

RawMode.enter()

// Window size changes.
signal(SIGWINCH, SIG_IGN)
let winch = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
winch.setEventHandler {
    let size = currentSize()
    Task { try? await transport.resize(size) }
}
winch.resume()

// stdin -> remote, in order, from a dedicated blocking reader thread.
let (input, inputSink) = AsyncStream.makeStream(of: Data.self)
Thread.detachNewThread {
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let n = read(STDIN_FILENO, &buffer, buffer.count)
        if n < 0, errno == EINTR { continue }
        if n <= 0 { break }
        inputSink.yield(Data(buffer[0..<n]))
    }
    inputSink.finish()
}
Task {
    for await chunk in input {
        do { try await transport.send(chunk) } catch { break }
    }
}

// remote -> stdout until the session ends.
var exitCode: Int32 = 0
for await event in transport.events {
    switch event {
    case .output(let data):
        writeAll(STDOUT_FILENO, data)
    case .connectivity:
        break
    case .closed(let error):
        if let error {
            RawMode.restore()
            FileHandle.standardError.write(Data("\r\nclack-cli: \(describe(error))\n".utf8))
            exitCode = 1
        }
    }
}
await transport.close()
RawMode.restore()
exit(exitCode)
