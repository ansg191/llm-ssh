import Foundation
import Network
import Synchronization
import TernSSH

/// The TCP connection under SSH. All of Tern's SSH traffic goes through here.
///
/// It uses Network.framework, so it follows the phone's settings: VPN and private relay rules, the
/// local network permission, the cellular data switch, and racing IPv6 against IPv4. Rust only asks
/// it to receive and send; it never sees a socket.
nonisolated final class NetworkTransport: Sendable {
    enum Failure: Error, Equatable {
        /// Looking up the name and trying every address took too long.
        case connectTimedOut
        /// The user hasn't let Tern use the local network.
        case localNetworkDenied
        /// This side closed the connection.
        case closed
        /// The phone left the network that the connection was made on.
        case networkChanged
        /// The network is there, but the server doesn't answer any more.
        case unresponsive
        case network(NWError)
    }

    enum Received: Sendable {
        case data(Data)
        case endOfStream
    }

    private enum Phase {
        case idle
        case connecting(@Sendable (Failure?) -> Void)
        case ready
        case ended
    }

    private struct State {
        var phase = Phase.idle
        /// The first thing that went wrong.
        var failure: Failure?
        var sawEndOfStream = false
        var isViable = true
        var hasOtherPath = false
        /// Bumped when either of the two above changes.
        var pathChanges = 0
        var onRestored: (@Sendable () -> Void)?
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.anshulg.tern.transport", qos: .userInitiated)
    private let state = Mutex(State())
    /// How long the old network may take to come back once another one is there.
    private let networkChangeGrace: DispatchTimeInterval

    init(host: String, port: NWEndpoint.Port, networkChangeGrace: DispatchTimeInterval = .seconds(5)) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        // Only for a server that vanishes while nothing else is going on: the path handlers below
        // notice the phone's own side. Asking more often would keep the cellular radio awake.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // Someone is typing: keystrokes go ahead of downloads in the phone's and the router's queues.
        parameters.serviceClass = .responsiveData
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        self.networkChangeGrace = networkChangeGrace
    }

    deinit { connection.cancel() }

    // MARK: Connecting

    /// Connects, or throws a `Failure`. Cancelling the task closes the connection.
    @concurrent
    static func connect(host: String, port: NWEndpoint.Port, timeout: DispatchTimeInterval = .seconds(15)) async throws -> NetworkTransport {
        let transport = NetworkTransport(host: host, port: port)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                transport.start(timeout: timeout) { failure in
                    if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
                }
            }
        } onCancel: {
            transport.close()
        }
        return transport
    }

    /// `completion` runs exactly once.
    private func start(timeout: DispatchTimeInterval, completion: @escaping @Sendable (Failure?) -> Void) {
        let isNew = state.withLock { state in
            guard case .idle = state.phase, state.failure == nil else { return false }
            state.phase = .connecting(completion)
            return true
        }
        guard isNew else {
            queue.async { completion(.closed) }
            return
        }
        connection.stateUpdateHandler = { [weak self] in self?.stateChanged($0) }
        connection.viabilityUpdateHandler = { [weak self] isViable in self?.pathChanged { $0.isViable = isViable } }
        connection.betterPathUpdateHandler = { [weak self] isThere in self?.pathChanged { $0.hasOtherPath = isThere } }
        // connectionTimeout is for one address. The name lookup and the other addresses need this too.
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self else { return }
            settle(isLocalNetworkDenied ? .localNetworkDenied : .connectTimedOut)
        }
        connection.start(queue: queue)
    }

    private var isLocalNetworkDenied: Bool { connection.currentPath?.unsatisfiedReason == .localNetworkDenied }

    private func stateChanged(_ newState: NWConnection.State) {
        switch newState {
        case .ready: settle(nil)
        // Every failure to connect arrives as .waiting: refused, no such host, no network. The
        // framework would sit there until the network changes; say what's wrong instead.
        case .waiting(let error):
            // Except while iOS asks about the local network: it connects by itself after a yes.
            if !isLocalNetworkDenied { settle(.network(error)) }
        // Once connected, the outstanding receive says what happened. Don't act on .failed then: a
        // clean close by both sides ends in it as well.
        case .failed(let error): settle(.network(error))
        case .cancelled: settle(.closed)
        case .setup, .preparing: break
        @unknown default: break
        }
    }

    /// Finishes connecting. Does nothing once that's done.
    private func settle(_ outcome: Failure?) {
        let settled = state.withLock { state -> (completion: @Sendable (Failure?) -> Void, failure: Failure?)? in
            guard case .connecting(let completion) = state.phase else { return nil }
            state.failure = state.failure ?? outcome
            state.phase = state.failure == nil ? .ready : .ended
            return (completion, state.failure)
        }
        guard let settled else { return }
        if settled.failure != nil { connection.cancel() }
        settled.completion(settled.failure)
    }

    // MARK: Changing networks

    /// Runs when the network is usable again after a gap: a lift, a tunnel, a Wi-Fi hiccup. The
    /// connection may or may not have survived it.
    func onRestored(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onRestored = action }
    }

    private func pathChanged(_ change: @Sendable (inout State) -> Void) {
        let (restored, moved, changes) = state.withLock { state -> ((@Sendable () -> Void)?, Bool, Int) in
            let wasViable = state.isViable
            change(&state)
            state.pathChanges += 1
            guard case .ready = state.phase else { return (nil, false, 0) }
            return (state.isViable && !wasViable ? state.onRestored : nil,
                    !state.isViable && state.hasOtherPath,
                    state.pathChanges)
        }
        restored?()
        guard moved else { return }
        // From Wi-Fi to cellular, say. TCP can't move along, so without this the terminal would look
        // alive until the keepalive gives up. The old network gets a moment to come back.
        giveUp(unlessChangedSince: changes)
    }

    private func giveUp(unlessChangedSince changes: Int) {
        let deadline = DispatchTime.now() + networkChangeGrace
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, state.withLock({ $0.pathChanges == changes }) else { return }
            // This late means that iOS had suspended Tern. The old network may be back by now, and the
            // news of it still in the queue.
            guard DispatchTime.now() < deadline + .seconds(1) else { return giveUp(unlessChangedSince: changes) }
            fail(.networkChanged)
        }
    }

    // MARK: Traffic

    /// Receives 1 to `maximumLength` bytes. One at a time.
    func receive(maximumLength: Int, completion: @escaping @Sendable (Result<Received, Failure>) -> Void) {
        // Receiving again after the end reports an error, not another end.
        guard !state.withLock({ $0.sawEndOfStream }) else {
            queue.async { completion(.success(.endOfStream)) }
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { [self] data, _, isComplete, error in
            let result = state.withLock { state -> Result<Received, Failure> in
                // The last bytes and the end can arrive together.
                if isComplete, error == nil, state.failure == nil { state.sawEndOfStream = true }
                if let data, !data.isEmpty { return .success(.data(data)) }
                // Both of these before the end: a cancel and a reset also arrive as complete.
                if let failure = state.failure { return .failure(failure) }
                if let error {
                    state.failure = .network(error)
                    return .failure(.network(error))
                }
                return isComplete ? .success(.endOfStream) : .success(.data(Data()))
            }
            completion(result)
        }
    }

    /// Completes once the system has taken the bytes, so a slow network slows the sender down.
    func send(_ data: Data, completion: @escaping @Sendable (Failure?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { [self] error in
            completion(error.map { error in
                state.withLock { state in
                    let failure = state.failure ?? .network(error)
                    state.failure = failure
                    return failure
                }
            })
        })
    }

    // MARK: Ending

    /// What ended the connection, or nil if it's fine or the server closed it.
    var failure: Failure? { state.withLock { $0.failure } }

    /// Closes the connection. Bytes whose send completed still go out.
    func close() { fail(.closed) }

    /// Gives the connection up for this reason. The first reason stays.
    func fail(_ failure: Failure) {
        state.withLock { $0.failure = $0.failure ?? failure }
        connection.cancel()
        queue.async { [self] in settle(failure) }
    }

    // MARK: Rust's side

    /// The functions Rust calls. They own a reference to this transport, until Rust releases it.
    func makeTernTransport() -> TernTransport {
        TernTransport(
            ctx: Unmanaged.passRetained(self).toOpaque(),
            receive: { ctx, max, reply in
                nonisolated(unsafe) let reply = reply
                NetworkTransport.from(ctx).receive(maximumLength: Int(max)) { result in
                    switch result {
                    case .success(.data(let data)): data.withSlice { tern_receive_finish(reply, $0, TernIoStatus_Ok) }
                    case .success(.endOfStream): tern_receive_finish(reply, TernSlice(), TernIoStatus_EndOfStream)
                    case .failure: tern_receive_finish(reply, TernSlice(), TernIoStatus_Failed)
                    }
                }
            },
            send: { ctx, data, count, reply in
                nonisolated(unsafe) let reply = reply
                NetworkTransport.from(ctx).send(TernSlice(data: data, len: count).copy) { failure in
                    tern_send_finish(reply, failure == nil ? TernIoStatus_Ok : TernIoStatus_Failed)
                }
            },
            close: { NetworkTransport.from($0).close() },
            release: { Unmanaged<NetworkTransport>.fromOpaque($0!).release() }
        )
    }

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> NetworkTransport {
        Unmanaged.fromOpaque(ctx!).takeUnretainedValue()
    }
}

// Without `nonisolated`, the conformance would only exist on the main actor.
nonisolated extension NetworkTransport.Failure: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .connectTimedOut, .network(.posix(.ETIMEDOUT)): "The server didn't answer in time."
        case .localNetworkDenied: "iOS doesn't let Tern reach your local network. Allow it in Settings > Privacy & Security > Local Network."
        case .closed: "The connection was closed."
        case .networkChanged: "The connection was lost when the network changed."
        case .unresponsive: "The connection was lost: the server stopped answering."
        case .network(.posix(.ECONNREFUSED)): "Connection refused. Is SSH running on that port?"
        case .network(.posix(.EHOSTUNREACH)), .network(.posix(.ENETUNREACH)): "The server can't be reached from this network."
        case .network(.posix(.ENETDOWN)): "There is no network connection."
        case .network(.posix(.ECONNABORTED)): "iOS ended the connection. That can happen while Tern is in the background, or when the network changes."
        case .network(.posix(.ECONNRESET)): "The server cut the connection off."
        case .network(.dns): "The host name couldn't be found."
        case .network(let error): error.localizedDescription
        }
    }
}
