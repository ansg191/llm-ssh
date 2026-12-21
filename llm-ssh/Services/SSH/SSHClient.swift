import Foundation
import Network
import NIOCore
import NIOSSH
import NIOTransportServices

nonisolated enum SSHClientError: LocalizedError, Equatable {
    case noCommonKeyExchange([String])
    case weakKeyExchange(String)
    case unsupportedProtocol(String)
    case malformedServerHello
    case serverSilent
    case publicKeyNotAccepted
    case authenticationFailed
    case hostKeyRejected
    case connectionClosed
    case ptyRefused
    case shellRefused
    case unsupportedKey(String)
    case proxyJumpUnsupported
    case connectFailed(String)

    var errorDescription: String? {
        switch self {
        case .noCommonKeyExchange(let offered):
            "The server and Tern share no key exchange method. The server offered: \(offered.joined(separator: ", "))."
        case .weakKeyExchange(let algorithm):
            "The server would only agree to \(algorithm), a 256-bit key exchange. Tern requires ECDH P-384 or P-521 (add ecdh-sha2-nistp384 to the server's KexAlgorithms)."
        case .unsupportedProtocol(let banner):
            "The server speaks an unsupported protocol (\(banner))."
        case .malformedServerHello:
            "The server's greeting couldn't be read. It may not be an SSH server."
        case .serverSilent:
            "The server didn't respond with an SSH greeting in time."
        case .publicKeyNotAccepted:
            "The server doesn't allow public key sign-in for this account."
        case .authenticationFailed:
            "The server rejected your key. Check that its public key is in ~/.ssh/authorized_keys for this user."
        case .hostKeyRejected:
            "Connection cancelled: the server's host key wasn't trusted."
        case .connectionClosed:
            "The connection was closed."
        case .ptyRefused:
            "The server refused to open a terminal."
        case .shellRefused:
            "The server refused to start a shell."
        case .unsupportedKey(let type):
            "Tern's SSH client can't sign in with \(type) keys yet. Pick an ECDSA P-384 or P-521 key for this host."
        case .proxyJumpUnsupported:
            "Connecting through a jump host isn't supported yet."
        case .connectFailed(let reason):
            reason
        }
    }
}

/// What a finished handshake tells us, for the status line.
nonisolated struct SSHConnectionInfo: Sendable {
    var keyExchange: String
    var serverBanner: String
    var hostKey: NIOSSHPublicKey
}

/// One authenticated SSH connection. Shells are session channels on it, so tabs share a connection.
nonisolated final class SSHConnection: @unchecked Sendable {
    let info: SSHConnectionInfo
    private let channel: Channel
    private let events: ConnectionEventsHandler

    private init(channel: Channel, info: SSHConnectionInfo, events: ConnectionEventsHandler) {
        self.channel = channel
        self.info = info
        self.events = events
    }

    /// Completes when the connection closes, with the error that closed it, if any.
    var closed: EventLoopFuture<Error?> {
        let events = events
        return channel.closeFuture.map { events.lastError }
    }

    var isActive: Bool { channel.isActive }

    static func connect(
        host: String,
        port: Int,
        username: String,
        privateKey: NIOSSHPrivateKey,
        validateHostKey: @escaping @Sendable (NIOSSHPublicKey) async throws -> Void
    ) async throws -> SSHConnection {
        let loop = NIOTSEventLoopGroup.singleton.next()
        let state = HandshakeState()
        let authenticated = loop.makePromise(of: Void.self)
        let events = ConnectionEventsHandler(authenticated: authenticated)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 15

        let bootstrap = NIOTSConnectionBootstrap(group: loop)
            .connectTimeout(.seconds(15))
            // Fail fast on "connection refused" instead of waiting for the network to change.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .tcpOptions(tcp)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let kexGuard = KexGuardHandler { result in
                        switch result {
                        case .success(let decision):
                            state.keyExchange = decision.algorithm
                            state.banner = decision.banner
                        case .failure(let error):
                            events.fail(error)
                        }
                    }
                    let ssh = NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: KeyAuthDelegate(username: username, key: privateKey),
                            serverAuthDelegate: HostKeyDelegate(state: state, validate: validateHostKey)
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    let sync = channel.pipeline.syncOperations
                    try sync.addHandler(kexGuard)
                    try sync.addHandler(ssh)
                    try sync.addHandler(events)
                }
            }

        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            // Settle the promise: NIO traps in debug builds when one is dropped unfulfilled.
            authenticated.fail(error)
            throw SSHConnection.describe(error)
        }

        // A server that never sends its greeting would otherwise hang here forever. Only the
        // greeting is timed: the host key prompt can wait as long as the user needs.
        loop.scheduleTask(in: .seconds(15)) {
            if state.keyExchange == nil { events.fail(SSHClientError.serverSilent) }
        }

        do {
            try await authenticated.futureResult.get()
        } catch {
            channel.close(promise: nil)
            throw SSHConnection.describe(error)
        }
        guard let kex = state.keyExchange, let hostKey = state.hostKey else {
            channel.close(promise: nil)
            throw SSHClientError.connectionClosed
        }
        return SSHConnection(
            channel: channel,
            info: SSHConnectionInfo(keyExchange: kex, serverBanner: state.banner ?? "", hostKey: hostKey),
            events: events
        )
    }

    func openShell(
        columns: Int,
        rows: Int,
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (Int?) -> Void
    ) async throws -> SSHShell {
        let handler = ShellChannelHandler(onData: onData, onClose: onClose)
        let child = try await openSessionChannel(handler)
        let shell = SSHShell(channel: child, handler: handler)
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: columns,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        guard try await shell.request(pty) else {
            shell.close()
            throw SSHClientError.ptyRefused
        }
        // Most servers only accept LANG/LC_* (AcceptEnv); a refusal is harmless.
        shell.send(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "LANG", value: "en_US.UTF-8"))
        shell.send(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "COLORTERM", value: "truecolor"))
        guard try await shell.request(SSHChannelRequestEvent.ShellRequest(wantReply: true)) else {
            shell.close()
            throw SSHClientError.shellRefused
        }
        return shell
    }

    /// Runs one command on its own channel (no PTY, no stdin) and collects its output.
    ///
    /// Output is capped at `maxBytes`, keeping the start and the end. When `timeout` passes or
    /// the calling task is cancelled, the channel is closed and the output so far is returned.
    func exec(_ command: String, timeout: Duration = .seconds(120), maxBytes: Int = 256 * 1024) async throws -> SSHExecResult {
        let collector = ExecCollector(maxBytes: maxBytes)
        let handler = ShellChannelHandler(
            onData: { collector.append($0) },
            onClose: { collector.finish($0) }
        )
        let child = try await openSessionChannel(handler)
        let shell = SSHShell(channel: child, handler: handler)
        guard try await shell.request(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)) else {
            shell.close()
            throw SSHClientError.connectFailed("The server refused to run the command.")
        }
        // Nothing to send: EOF on stdin so commands that read it don't wait forever.
        child.eventLoop.execute { handler.closeInput(of: child) }

        let timedOut = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { _ = await collector.wait(); return false }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    if Task.isCancelled { return false }
                    // OpenSSH confirms the close only once the process exits, so stop waiting now.
                    // Without a TTY the process isn't hung up; it ends on its own or on its next write.
                    child.close(promise: nil)
                    collector.finish(nil)
                    return true
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
        } onCancel: {
            child.close(promise: nil)
            collector.finish(nil)
        }
        let status = await collector.wait()
        let (output, truncated) = collector.text()
        return SSHExecResult(output: output, exitStatus: status, truncated: truncated, timedOut: timedOut)
    }

    private func openSessionChannel(_ handler: ShellChannelHandler) async throws -> Channel {
        let channel = self.channel
        return try await channel.eventLoop.flatSubmit {
            let promise = channel.eventLoop.makePromise(of: Channel.self)
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                        try child.pipeline.syncOperations.addHandler(handler)
                    }
                }
            } catch {
                promise.fail(error)
            }
            return promise.futureResult
        }.get()
    }

    func close() {
        channel.close(promise: nil)
    }

    /// Turns transport and protocol errors into messages a person can act on.
    static func describe(_ error: Error) -> Error {
        if error is SSHClientError || error is HostKeyError { return error }
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code) where code == .ECONNREFUSED:
                return SSHClientError.connectFailed("Connection refused. Is SSH running on that port?")
            case .posix(let code) where code == .ETIMEDOUT:
                return SSHClientError.connectFailed("The server didn't answer in time.")
            case .posix(let code) where code == .EHOSTUNREACH || code == .ENETUNREACH:
                return SSHClientError.connectFailed("The server can't be reached from this network.")
            case .dns:
                return SSHClientError.connectFailed("The host name couldn't be found.")
            default:
                return SSHClientError.connectFailed(nwError.localizedDescription)
            }
        }
        if error is ChannelError {
            if case ChannelError.connectTimeout = error {
                return SSHClientError.connectFailed("The server didn't answer in time.")
            }
            return SSHClientError.connectionClosed
        }
        if let sshError = error as? NIOSSHError {
            switch sshError.type {
            case .keyExchangeNegotiationFailure:
                return SSHClientError.connectFailed("The server and Tern share no encryption method (Tern needs AES-GCM).")
            case .invalidExchangeHashSignature, .invalidHostKeyForKeyExchange:
                return SSHClientError.connectFailed("The server's host key signature didn't verify. The connection may be tampered with.")
            default:
                return SSHClientError.connectFailed("SSH error: \(sshError)")
            }
        }
        return error
    }
}

/// One interactive shell (a session channel with a PTY).
nonisolated final class SSHShell: @unchecked Sendable {
    private let channel: Channel
    private let handler: ShellChannelHandler

    fileprivate init(channel: Channel, handler: ShellChannelHandler) {
        self.channel = channel
        self.handler = handler
    }

    var isActive: Bool { channel.isActive }

    func write<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        var buffer = channel.allocator.buffer(capacity: 64)
        buffer.writeBytes(bytes)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(columns: Int, rows: Int) {
        send(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: columns,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        ))
    }

    /// Round-trips a harmless channel request. Any reply (even "refused") proves the link is alive.
    func ping(timeout: TimeAmount = .seconds(5)) async -> Bool {
        let probe = SSHChannelRequestEvent.EnvironmentRequest(wantReply: true, name: "TERN_KEEPALIVE", value: "1")
        let reply = channel.eventLoop.flatSubmit { [channel, handler] in
            let promise = channel.eventLoop.makePromise(of: Bool.self)
            handler.pendingReplies.append(promise)
            channel.triggerUserOutboundEvent(probe).cascadeFailure(to: promise)
            channel.eventLoop.scheduleTask(in: timeout) { promise.fail(SSHClientError.connectionClosed) }
            return promise.futureResult
        }
        do {
            _ = try await reply.get()
            return true
        } catch {
            return false
        }
    }

    func close() {
        channel.close(promise: nil)
    }

    fileprivate func send(_ event: Any) {
        channel.triggerUserOutboundEvent(event, promise: nil)
    }

    /// Sends a want-reply request and waits for success (true) or failure (false).
    fileprivate func request(_ event: Any) async throws -> Bool {
        try await channel.eventLoop.flatSubmit { [channel, handler] in
            let promise = channel.eventLoop.makePromise(of: Bool.self)
            handler.pendingReplies.append(promise)
            channel.triggerUserOutboundEvent(event).cascadeFailure(to: promise)
            return promise.futureResult
        }.get()
    }
}

// MARK: - Pipeline pieces

/// Mutable handshake facts, touched only on the connection's event loop.
nonisolated private final class HandshakeState: @unchecked Sendable {
    var keyExchange: String?
    var banner: String?
    var hostKey: NIOSSHPublicKey?
}

nonisolated private final class KeyAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let key: NIOSSHPrivateKey
    private var offered = false

    init(username: String, key: NIOSSHPrivateKey) {
        self.username = username
        self.key = key
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHClientError.publicKeyNotAccepted)
            return
        }
        guard !offered else {
            // Asked again: the server turned the key down.
            nextChallengePromise.fail(SSHClientError.authenticationFailed)
            return
        }
        offered = true
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: username,
            serviceName: "",
            offer: .privateKey(.init(privateKey: key))
        ))
    }
}

nonisolated private final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let state: HandshakeState
    private let validate: @Sendable (NIOSSHPublicKey) async throws -> Void

    init(state: HandshakeState, validate: @escaping @Sendable (NIOSSHPublicKey) async throws -> Void) {
        self.state = state
        self.validate = validate
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        state.hostKey = hostKey
        let validate = validate
        validationCompletePromise.completeWithTask { try await validate(hostKey) }
    }
}

/// Reports when authentication finishes and remembers the error that ends the connection.
nonisolated private final class ConnectionEventsHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let authenticated: EventLoopPromise<Void>
    private(set) var lastError: Error?
    private var context: ChannelHandlerContext?

    init(authenticated: EventLoopPromise<Void>) {
        self.authenticated = authenticated
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    /// Fails the handshake (or the live connection) with a specific reason. Event loop only.
    func fail(_ error: Error) {
        if lastError == nil { lastError = error }
        authenticated.fail(error)
        context?.close(promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            authenticated.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        authenticated.fail(lastError ?? SSHClientError.connectionClosed)
        context.fireChannelInactive()
    }
}

/// What a command run with `SSHConnection.exec` produced. stdout and stderr are interleaved.
nonisolated struct SSHExecResult: Sendable {
    var output: String
    var exitStatus: Int?
    var truncated: Bool
    var timedOut: Bool
}

/// Collects exec output from the event loop, keeping the head and tail when it gets long.
nonisolated private final class ExecCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let headLimit: Int
    private let tailLimit: Int
    private var head: [UInt8] = []
    private var tail: [UInt8] = []
    private var dropped = 0
    private var finished: Int??
    private var waiters: [CheckedContinuation<Int?, Never>] = []

    init(maxBytes: Int) {
        headLimit = maxBytes / 4
        tailLimit = maxBytes - maxBytes / 4
    }

    func append(_ bytes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        var rest = bytes[...]
        if head.count < headLimit {
            let take = min(headLimit - head.count, rest.count)
            head.append(contentsOf: rest.prefix(take))
            rest = rest.dropFirst(take)
        }
        tail.append(contentsOf: rest)
        if tail.count > tailLimit * 2 {
            let excess = tail.count - tailLimit
            dropped += excess
            tail.removeFirst(excess)
        }
    }

    func finish(_ status: Int?) {
        lock.lock()
        guard finished == nil else { lock.unlock(); return }
        finished = .some(status)
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: status) }
    }

    func wait() async -> Int? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let finished {
                lock.unlock()
                continuation.resume(returning: finished)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func text() -> (String, Bool) {
        lock.lock()
        defer { lock.unlock() }
        var tailBytes = tail
        var skipped = dropped
        if tailBytes.count > tailLimit {
            skipped += tailBytes.count - tailLimit
            tailBytes.removeFirst(tailBytes.count - tailLimit)
        }
        guard skipped > 0 else { return (String(decoding: head + tailBytes, as: UTF8.self), false) }
        let marker = "\n… [\(skipped) bytes of output not kept] …\n"
        return (String(decoding: head, as: UTF8.self) + marker + String(decoding: tailBytes, as: UTF8.self), true)
    }
}

nonisolated private final class ShellChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    /// Promises for want-reply requests; the server answers them in order (RFC 4254 §5.4).
    var pendingReplies = CircularBuffer<EventLoopPromise<Bool>>()
    private var exitStatus: Int?
    private var inputClosed = false
    private let onData: @Sendable ([UInt8]) -> Void
    private let onClose: @Sendable (Int?) -> Void

    init(onData: @escaping @Sendable ([UInt8]) -> Void, onClose: @escaping @Sendable (Int?) -> Void) {
        self.onData = onData
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = message.data,
              let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
        onData(bytes)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            pendingReplies.popFirst()?.succeed(true)
        case is ChannelFailureEvent:
            pendingReplies.popFirst()?.succeed(false)
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
            if inputClosed { context.close(promise: nil) }
        case is SSHChannelRequestEvent.ExitSignal:
            if inputClosed { context.close(promise: nil) }
        case ChannelEvent.inputClosed:
            // The server's output can end before the program exits. Closing now could make the
            // server drop the exit status, so wait for it (or a signal); the server closes the
            // channel itself after sending either.
            inputClosed = true
            if exitStatus != nil { context.close(promise: nil) }
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    /// Sends EOF on the command's stdin. Call on the channel's event loop. Skipped once the server's
    /// output has ended: the program is done writing by then, and swift-nio-ssh 0.15 rejects an EOF
    /// sent after the peer's ("Sent EOF out of sequence"), closing the channel before the exit status arrives.
    func closeInput(of channel: Channel) {
        guard !inputClosed else { return }
        channel.close(mode: .output, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        while let promise = pendingReplies.popFirst() {
            promise.fail(SSHClientError.connectionClosed)
        }
        onClose(exitStatus)
        context.fireChannelInactive()
    }
}
