import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import XCTest

/// A tiny SSH server on 127.0.0.1 built from swift-nio-ssh's server role, so the client can
/// be tested with no network, no env vars and full control over the server's behaviour
/// (including going silent without closing TCP).
///
/// Session "commands" (exec or, for a shell, the first line typed) are a fixed vocabulary:
///   split          stdout "out\n", stderr "err\n", exit 3
///   binary         stdout bytes 0...255 (raw: no PTY translation), exit 0
///   cat            copies stdin to stdout until EOF, exit 0
///   env            stdout "NAME=value\n" for each env request received, sorted, exit 0
///   hang           never answers or exits
///   signal         exit-signal TERM
///   shell (or a shell request): echoes input until "exit\r" or EOF
///
/// Sign-in follows an `AuthPolicy`: by default password ("correct horse") or the authorized
/// key; a policy can offer keyboard-interactive rounds instead, or after the key.
final class InProcessSSHServer: @unchecked Sendable {
    /// One keyboard-interactive round: the questions, and the answers that pass it.
    struct Round: Sendable {
        var name = ""
        var instruction = ""
        var prompts: [(text: String, echo: Bool)]
        var answers: [String]
    }

    struct AuthPolicy: Sendable {
        /// What the server says it accepts (and, for password and publickey, accepts).
        var methods: NIOSSHAvailableUserAuthenticationMethods = [.password, .publicKey]
        /// The keyboard-interactive exchange; every round must be answered right.
        var rounds: [Round] = []
        /// A right key is only half: it answers partial success, then keyboard-interactive.
        var keyThenKeyboardInteractive = false
        /// A right password is only half, likewise.
        var passwordThenKeyboardInteractive = false
        /// A right key is only half, then a password (AuthenticationMethods publickey,password).
        var keyThenPassword = false

        static let `default` = AuthPolicy()

        /// PAM-style: keyboard-interactive only, one "Password: " (no echo) round.
        static func pamPassword(_ password: String) -> AuthPolicy {
            AuthPolicy(methods: [.keyboardInteractive],
                       rounds: [Round(prompts: [("Password: ", false)], answers: [password])])
        }
    }

    /// What the server saw: the questions it sent and the answers it got.
    struct Exchange: Sendable, Equatable {
        var questions: [[String]] = []
        var answers: [[String]] = []
        var methods: [String] = []
    }

    let port: Int
    let hostKey: NIOSSHPrivateKey
    let username = "tester"
    let password = "correct horse"
    private let listener: Channel
    private let state: State

    final class State: @unchecked Sendable {
        let lock = NSLock()
        var connections: [Channel] = []
        var keepaliveProbes = 0
        var authorizedKey: NIOSSHPublicKey?
        var policy = AuthPolicy.default
        var exchange = Exchange()
    }

    /// Everything the clients so far were asked and answered (all connections).
    var exchange: Exchange { state.lock.withLock { state.exchange } }

    var keepaliveProbes: Int { state.lock.withLock { state.keepaliveProbes } }

    static func start(authorizedKey: NIOSSHPublicKey? = nil, hostKey: NIOSSHPrivateKey? = nil,
                      policy: AuthPolicy = .default) async throws -> InProcessSSHServer {
        let hostKey = hostKey ?? NIOSSHPrivateKey(ed25519Key: .init())
        let state = State()
        state.authorizedKey = authorizedKey
        state.policy = policy
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    state.lock.withLock { state.connections.append(channel) }
                    var config = SSHServerConfiguration(
                        hostKeys: [hostKey],
                        userAuthDelegate: AuthDelegate(state: state),
                        globalRequestDelegate: ProbeCounter(state: state)
                    )
                    config.maxAuthAttempts = 10
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(config),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { child, type in
                            child.eventLoop.makeCompletedFuture {
                                guard case .session = type else { throw ChannelError.operationUnsupported }
                                try child.pipeline.syncOperations.addHandler(FakeSession())
                            }
                        }
                    ))
                    try channel.pipeline.syncOperations.addHandler(CloseOnError())
                }
            }
        let listener = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        return InProcessSSHServer(port: listener.localAddress!.port!, hostKey: hostKey, listener: listener, state: state)
    }

    private init(port: Int, hostKey: NIOSSHPrivateKey, listener: Channel, state: State) {
        self.port = port
        self.hostKey = hostKey
        self.listener = listener
        self.state = state
    }

    /// Stop reading from every connection: the server goes silent but TCP stays up.
    func freeze() async throws {
        let connections = state.lock.withLock { state.connections }
        for connection in connections {
            try await connection.setOption(ChannelOptions.autoRead, value: false).get()
        }
    }

    func stop() async {
        let connections = state.lock.withLock { state.connections }
        for connection in connections { try? await connection.close() }
        try? await listener.close()
    }

    // MARK: Server pieces

    /// One per connection, so the keyboard-interactive round count is per connection.
    final class AuthDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
        let state: State
        private let policy: AuthPolicy
        private var round = 0
        /// The first factor passed; only keyboard-interactive (or password) is left.
        private var halfway = false

        init(state: State) {
            self.state = state
            self.policy = state.lock.withLock { state.policy }
        }

        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
            if halfway { return policy.keyThenPassword ? [.password] : [.keyboardInteractive] }
            return policy.methods
        }

        func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            guard request.username == "tester" else { return responsePromise.succeed(.failure) }
            let methods = supportedAuthenticationMethods
            switch request.request {
            case .password(let password):
                note("password")
                guard methods.contains(.password), password.password == (halfway ? "second" : "correct horse") else {
                    return responsePromise.succeed(.failure)
                }
                if !halfway, policy.passwordThenKeyboardInteractive {
                    halfway = true
                    return responsePromise.succeed(.partialSuccess(remainingMethods: [.keyboardInteractive]))
                }
                responsePromise.succeed(.success)
            case .publicKey(let key):
                note("publickey")
                // swift-nio-ssh has already verified the signature at this point.
                let authorized = state.lock.withLock { state.authorizedKey }
                guard methods.contains(.publicKey), authorized == key.publicKey else { return responsePromise.succeed(.failure) }
                if policy.keyThenKeyboardInteractive || policy.keyThenPassword {
                    halfway = true
                    return responsePromise.succeed(.partialSuccess(remainingMethods: policy.keyThenPassword ? [.password] : [.keyboardInteractive]))
                }
                responsePromise.succeed(.success)
            case .keyboardInteractive:
                note("keyboard-interactive")
                guard methods.contains(.keyboardInteractive), !policy.rounds.isEmpty else { return responsePromise.succeed(.failure) }
                round = 0
                responsePromise.succeed(.keyboardInteractive(challenge(0)))
            case .keyboardInteractiveResponse(let response):
                state.lock.withLock { state.exchange.answers.append(response.responses) }
                guard round < policy.rounds.count, response.responses == policy.rounds[round].answers else {
                    round = 0
                    return responsePromise.succeed(.failure)
                }
                round += 1
                if round < policy.rounds.count { return responsePromise.succeed(.keyboardInteractive(challenge(round))) }
                responsePromise.succeed(.success)
            default:
                responsePromise.succeed(.failure)
            }
        }

        private func challenge(_ index: Int) -> NIOSSHKeyboardInteractiveChallenge {
            let round = policy.rounds[index]
            state.lock.withLock { state.exchange.questions.append(round.prompts.map(\.text)) }
            return NIOSSHKeyboardInteractiveChallenge(
                name: round.name, instruction: round.instruction,
                prompts: round.prompts.map { .init(prompt: $0.text, echo: $0.echo) })
        }

        private func note(_ method: String) {
            state.lock.withLock { state.exchange.methods.append(method) }
        }
    }

    /// Counts the client's keepalive probes (a cancel-tcpip-forward) and refuses them,
    /// which is what OpenSSH answers too.
    final class ProbeCounter: GlobalRequestDelegate, @unchecked Sendable {
        let state: State
        init(state: State) { self.state = state }
        func tcpForwardingRequest(_ request: GlobalRequest.TCPForwardingRequest, handler: NIOSSHHandler, promise: EventLoopPromise<GlobalRequest.TCPForwardingResponse>) {
            state.lock.withLock { state.keepaliveProbes += 1 }
            promise.fail(ChannelError.operationUnsupported)
        }
    }

    final class CloseOnError: ChannelInboundHandler {
        typealias InboundIn = Any
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    }

    final class FakeSession: ChannelInboundHandler {
        typealias InboundIn = SSHChannelData
        private var environment: [String: String] = [:]
        private var mode: Mode = .idle
        private var line = ""

        enum Mode { case idle, cat, shell }

        func handlerAdded(context: ChannelHandlerContext) {
            context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            switch event {
            case let env as SSHChannelRequestEvent.EnvironmentRequest:
                environment[env.name] = env.value
                if env.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
            case let pty as SSHChannelRequestEvent.PseudoTerminalRequest:
                if pty.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
            case let shell as SSHChannelRequestEvent.ShellRequest:
                if shell.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
                mode = .shell
                write(context, "fake-shell$ ")
            case let exec as SSHChannelRequestEvent.ExecRequest:
                if exec.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
                run(exec.command, context)
            case ChannelEvent.inputClosed:
                if mode == .cat || mode == .shell { finish(context, status: 0) }
            default:
                context.fireUserInboundEventTriggered(event)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let message = unwrapInboundIn(data)
            guard case .byteBuffer(let buffer) = message.data, message.type == .channel else { return }
            switch mode {
            case .cat:
                context.writeAndFlush(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: nil)
            case .shell:
                let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
                write(context, text) // echo, like a tty would
                line += text
                if line.hasSuffix("exit\r") { finish(context, status: 0) }
                if line.hasSuffix("\r") { line = "" }
            case .idle:
                break
            }
        }

        private func run(_ command: String, _ context: ChannelHandlerContext) {
            switch command {
            case "split":
                write(context, "out\n")
                write(context, "err\n", stderr: true)
                finish(context, status: 3)
            case "binary":
                context.writeAndFlush(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: Array(0...255))))), promise: nil)
                finish(context, status: 0)
            case "cat":
                mode = .cat
            case "env":
                write(context, environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined())
                finish(context, status: 0)
            case "hang":
                write(context, "started\n")
            case "signal":
                context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitSignal(signalName: "TERM", errorMessage: "", language: "", dumpedCore: false), promise: nil)
                context.close(promise: nil)
            default:
                write(context, "unknown command: \(command)\n", stderr: true)
                finish(context, status: 127)
            }
        }

        private func write(_ context: ChannelHandlerContext, _ text: String, stderr: Bool = false) {
            let data = SSHChannelData(type: stderr ? .stdErr : .channel, data: .byteBuffer(ByteBuffer(string: text)))
            context.writeAndFlush(NIOAny(data), promise: nil)
        }

        private func finish(_ context: ChannelHandlerContext, status: Int) {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: status), promise: nil)
            context.close(promise: nil)
        }
    }
}
