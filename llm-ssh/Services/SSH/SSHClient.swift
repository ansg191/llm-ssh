import Foundation
import Network
import Synchronization
import TernSSH

nonisolated enum SSHClientError: LocalizedError, Equatable {
  case noCommonKeyExchange(String)
  case weakKeyExchange(String)
  case unsupportedProtocol(String)
  case malformedServerHello
  case serverSilent
  case publicKeyNotAccepted
  case authenticationFailed
  case mldsaKeyRejected
  case hostKeyRejected
  case connectionClosed
  case ptyRefused
  case shellRefused
  /// tmux gave up before the session was there, maybe with a reason.
  case tmuxFailed(String)
  /// tmux didn't say anything for too long.
  case tmuxSilent
  /// The server couldn't do something with an agent, maybe with a reason.
  case agentFailed(String)
  /// The server didn't answer in time about an agent.
  case agentSilent
  /// The folder for an agent isn't there, or the user may not enter it.
  case folderMissing
  case unsupportedKey(String)
  case proxyJumpUnsupported
  case connectFailed(String)

  var errorDescription: String? {
    switch self {
    case .noCommonKeyExchange(let offered):
      "The server and Tern share no key exchange method. The server offered: \(offered)."
    case .weakKeyExchange(let algorithm):
      """
      The server would only agree to \(algorithm), a 256-bit key exchange. Tern requires a \
      post-quantum exchange, or ECDH P-384 or P-521 (add mlkem768x25519-sha256 or \
      ecdh-sha2-nistp384 to the server's KexAlgorithms).
      """
    case .unsupportedProtocol(let banner):
      "The server speaks an unsupported protocol (\(banner))."
    case .malformedServerHello:
      "The server's greeting couldn't be read. It may not be an SSH server."
    case .serverSilent:
      "The server didn't respond with an SSH greeting in time."
    case .publicKeyNotAccepted:
      "The server doesn't allow public key sign-in for this account."
    case .authenticationFailed:
      """
      The server rejected your key. Check that its public key is in ~/.ssh/authorized_keys for \
      this user.
      """
    case .mldsaKeyRejected:
      """
      The server rejected your ML-DSA key. Most servers, OpenSSH included, don't accept this key \
      type yet: pick an ECDSA or RSA key for this host. If yours does, check that the public key \
      is in ~/.ssh/authorized_keys for this user.
      """
    case .hostKeyRejected:
      "Connection cancelled: the server's host key wasn't trusted."
    case .connectionClosed:
      "The connection was closed."
    case .ptyRefused:
      "The server refused to open a terminal."
    case .shellRefused:
      "The server refused to start a shell."
    case .tmuxFailed, .tmuxSilent:
      tmuxSummary.map { $0 + "." }
    case .agentFailed(""):
      "The server couldn't do that."
    case .agentFailed(let reason):
      "The server couldn't do that: \(reason)"
    case .agentSilent:
      "The server didn't answer in time."
    case .folderMissing:
      "There's no such folder on the server, or you may not open it."
    case .unsupportedKey(let type):
      "Tern can't sign in with \(type) keys. Pick another key for this host."
    case .proxyJumpUnsupported:
      "Connecting through a jump host isn't supported yet."
    case .connectFailed(let reason):
      reason
    }
  }

  /// Turns Rust's error codes into messages a person can act on.
  init(_ error: RustError) {
    let detail = error.detail
    self =
      switch error.code {
      case TernErrorCode_NoCommonKeyExchange: .noCommonKeyExchange(detail)
      case TernErrorCode_WeakKeyExchange: .weakKeyExchange(detail)
      case TernErrorCode_NoCommonCipher:
        .connectFailed(
          """
          The server and Tern share no encryption method. Tern needs AES-GCM or ChaCha20-Poly1305; \
          the server offered: \(detail).
          """
        )
      case TernErrorCode_NoCommonHostKey:
        .connectFailed(
          "Tern doesn't support any of the server's host key types. The server offered: \(detail)."
        )
      case TernErrorCode_UnsupportedProtocol: .unsupportedProtocol(detail)
      case TernErrorCode_MalformedServerHello: .malformedServerHello
      case TernErrorCode_ServerSilent: .serverSilent
      case TernErrorCode_BadHostKeySignature:
        .connectFailed(
          """
          The server's host key signature couldn't be verified. The connection may be tampered \
          with, or the server's RSA key is larger than 8192 bits, which Tern can't check.
          """
        )
      case TernErrorCode_HostKeyRejected: .hostKeyRejected
      case TernErrorCode_PublicKeyNotAccepted: .publicKeyNotAccepted
      case TernErrorCode_AuthenticationFailed: .authenticationFailed
      case TernErrorCode_MoreAuthenticationNeeded:
        .connectFailed(
          """
          The server accepted your key but wants another sign-in step too, such as a password. \
          Tern only signs in with keys.
          """
        )
      case TernErrorCode_SigningFailed: .connectFailed("This key couldn't sign in.")
      case TernErrorCode_RsaSha1Only:
        .connectFailed(
          """
          The server only accepts RSA signatures made with SHA-1, which isn't safe any more. Pick \
          an ECDSA key for this host.
          """
        )
      case TernErrorCode_ConnectionClosed, TernErrorCode_TransportFailed: .connectionClosed
      case TernErrorCode_ServerDisconnected:
        .connectFailed("The server closed the connection: \(detail)")
      case TernErrorCode_Protocol: .connectFailed("SSH error: \(detail).")
      case TernErrorCode_ChannelRefused:
        .connectFailed("The server refused to open a session: \(detail).")
      case TernErrorCode_PtyRefused: .ptyRefused
      case TernErrorCode_ShellRefused: .shellRefused
      case TernErrorCode_TmuxFailed: .tmuxFailed(detail)
      case TernErrorCode_TmuxSilent: .tmuxSilent
      case TernErrorCode_AgentFailed: .agentFailed(detail)
      case TernErrorCode_AgentSilent: .agentSilent
      case TernErrorCode_FolderMissing: .folderMissing
      case TernErrorCode_ExecRefused: .connectFailed("The server refused to run the command.")
      default: .connectFailed("Something went wrong inside Tern. \(detail)")
      }
  }
}

/// What a finished handshake tells us, for the status line.
nonisolated struct SSHConnectionInfo: Sendable {
  var keyExchange: KeyExchange
  var serverBanner: String
  var hostKey: PresentedHostKey
}

/// One authenticated SSH connection.
///
/// Shells are session channels on it, so tabs share a connection.
///
/// Rust (rust/src) speaks SSH; the bytes go through a `NetworkTransport`. Everything this throws
/// has a description that can be shown.
nonisolated final class SSHConnection: Sendable {
  let info: SSHConnectionInfo
  private let handle: RustHandle
  private let transport: NetworkTransport

  private init(handle: consuming RustHandle, transport: NetworkTransport, hostKey: PresentedHostKey)
  {
    info = SSHConnectionInfo(
      keyExchange: KeyExchange(
        algorithm: unsafe handle.use { unsafe tern_connection_key_exchange($0).string }
      ),
      serverBanner: unsafe handle.use { unsafe tern_connection_server_banner($0).string },
      hostKey: hostKey
    )
    self.handle = handle
    self.transport = transport
  }

  /// Connects and signs in.
  ///
  /// Whatever `validateHostKey` throws ends the attempt and is thrown from here; it can take as
  /// long as the user needs. Cancelling the task closes the connection.
  static func connect(
    host: String,
    port: Int,
    username: String,
    privateKey: SigningKey,
    validateHostKey: @escaping @Sendable (PresentedHostKey) async throws -> Void
  ) async throws -> SSHConnection {
    guard let port = UInt16(exactly: port).flatMap(NWEndpoint.Port.init(rawValue:)) else {
      throw SSHClientError.connectFailed("Port must be between 1 and 65535.")
    }
    RustRuntime.start()
    let transport = try await NetworkTransport.connect(host: host, port: port)
    let check = HostKeyCheck(validateHostKey)
    do {
      let raw = try await unsafe RustRuntime.object { out, error in
        unsafe privateKey.handle.use { key in
          unsafe Data(username.utf8).withSlice { username in
            let options = unsafe TernConnectOptions(
              username: username,
              key: key,
              transport: transport.makeTernTransport(),
              host_key_check: check.makeTernCheck(),
              // Only the greeting is timed, not the user at the host key prompt.
              greeting_timeout_ms: 15_000
            )
            return unsafe tern_connect(options, out, error)
          }
        }
      }
      let handle = unsafe RustHandle(owning: raw, freedBy: tern_connection_free)
      return SSHConnection(handle: handle, transport: transport, hostKey: check.hostKey)
    } catch let error as RustError {
      switch error.code {
      case TernErrorCode_HostKeyRejected: throw check.failure ?? SSHClientError(error)
      case TernErrorCode_SigningFailed: throw privateKey.signingFailure ?? SSHClientError(error)
      case TernErrorCode_AuthenticationFailed where privateKey.kind.isSecureEnclave:
        throw SSHClientError.mldsaKeyRejected
      default: throw describe(error, transport: transport)
      }
    }
  }

  /// Rust only knows that the network failed.
  ///
  /// The transport knows why, unless Tern itself closed it.
  private static func describe(_ error: RustError, transport: NetworkTransport) -> any Error {
    switch error.code {
    case TernErrorCode_TransportFailed, TernErrorCode_ConnectionClosed:
      if let failure = transport.failure, failure != .closed { return failure }
      return SSHClientError(error)
    default: return SSHClientError(error)
    }
  }

  // MARK: Life and death

  /// False as soon as either side has started to close.
  var isActive: Bool { unsafe handle.use { unsafe tern_connection_is_active($0) } }

  /// Waits for the connection to end.
  ///
  /// Returns what ended it, or nil if it was simply closed.
  func waitUntilClosed() async -> (any Error)? {
    let error = unsafe Slot<OpaquePointer?>(nil)
    await unsafe RustTask(handle.use { unsafe tern_connection_wait_closed($0, error.pointer) })
      .finish()
    guard let ended = unsafe OwnedError(owning: error.value) else { return nil }
    return Self.describe(RustError(ended), transport: transport)
  }

  /// Asks the server for a sign of life.
  ///
  /// The limit leaves time for a phone's radio to wake up.
  func ping(timeout: Duration = .seconds(10)) async -> Bool {
    let alive = Slot(false)
    let limit = UInt32(clamping: Int(timeout / .milliseconds(1)))
    await unsafe RustTask(handle.use { unsafe tern_connection_ping($0, limit, alive.pointer) })
      .finish()
    return unsafe alive.value
  }

  /// Runs when the network is usable again after a gap.
  ///
  /// The connection may not have survived it.
  func onNetworkRestored(_ action: @escaping @Sendable () -> Void) {
    transport.onRestored(action)
  }

  /// Says goodbye and closes.
  func close() { unsafe handle.use { unsafe tern_connection_close($0) } }

  /// Gives up on a server that stopped answering.
  ///
  /// A goodbye would only wait for it again.
  func abandon() -> any Error {
    transport.fail(.unresponsive)
    return transport.failure ?? NetworkTransport.Failure.unresponsive
  }

  // MARK: Channels

  /// Opens a login shell in a terminal of this size.
  func openShell(columns: Int, rows: Int) async throws -> SSHChannel {
    try await unsafe openChannel { connection, out, error in
      unsafe tern_connection_open_shell(
        connection,
        UInt32(clamping: columns),
        UInt32(clamping: rows),
        out,
        error
      )
    }
  }

  /// Runs one command on its own channel (no PTY, no stdin) and collects its output.
  ///
  /// Output is capped at `maxBytes`, keeping the start and the end. When `timeout` passes or
  /// the calling task is cancelled, the channel is closed and the output so far is returned.
  func exec(
    _ command: String,
    timeout: Duration = .seconds(120),
    maxBytes: Int = 256 * 1024
  ) async throws -> SSHExecResult {
    try await withThrowingTaskGroup(of: SSHExecResult?.self) { group in
      group.addTask { try await self.run(command, maxBytes: maxBytes) }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      defer { group.cancelAll() }
      if let finished = try await group.next() ?? nil { return finished }
      // Out of time, unless the caller cancelled. Either way the command's task now closes the
      // channel. The server confirms that only once the process exits, so nobody waits for it:
      // without a TTY the process isn't hung up, and ends on its own or on its next write.
      let timedOut = !Task.isCancelled
      group.cancelAll()
      var partial = try await group.next() ?? nil
      partial?.timedOut = timedOut
      return partial
        ?? SSHExecResult(output: "", exitStatus: nil, truncated: false, timedOut: timedOut)
    }
  }

  /// Runs a command to its end, or until this task is cancelled.
  private func run(_ command: String, maxBytes: Int) async throws -> SSHExecResult {
    var capture = OutputCapture(maxBytes: maxBytes)
    let channel: SSHChannel
    do {
      channel = try await unsafe openChannel { connection, out, error in
        unsafe Data(command.utf8).withSlice {
          unsafe tern_connection_exec(connection, $0, out, error)
        }
      }
    } catch is CancellationError {
      return capture.result(exitStatus: nil)
    }
    defer { channel.close() }
    while let event = await channel.read() {
      switch event {
      case .output(let bytes): capture.append(bytes)
      case .closed(let exitStatus, _): return capture.result(exitStatus: exitStatus)
      // Only from tmux.
      case .screen, .cursorRow, .program: continue
      }
    }
    return capture.result(exitStatus: nil)
  }

  private func openChannel(
    tmux: TmuxServer? = nil,
    _ start: (
      _ connection: OpaquePointer, UnsafeMutablePointer<OpaquePointer?>,
      UnsafeMutablePointer<OpaquePointer?>
    ) -> OpaquePointer?
  ) async throws -> SSHChannel {
    do {
      let raw = try await unsafe RustRuntime.object { out, error in
        unsafe handle.use { unsafe start($0, out, error) }
      }
      return unsafe SSHChannel(RustHandle(owning: raw, freedBy: tern_channel_free), tmux: tmux)
    } catch let error as RustError {
      throw Self.describe(error, transport: transport)
    }
  }

  // MARK: tmux

  /// Looks for tmux on the server without starting it, also at a path that the user gave.
  ///
  /// - Parameters:
  ///   - customPath: That path, or empty if there is none.
  ///   - limit: How long the search may take.
  /// - Returns: What it found, which is inconclusive if the search didn't get to its end in time.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server refuses or the connection ends, or a `NetworkTransport.Failure` if the network fails.
  func findTmux(customPath: String, limit: Duration = .seconds(10)) async throws -> TmuxDetection {
    let limit = UInt32(clamping: Int(limit / .milliseconds(1)))
    let findings = try await unsafe ask(TernTmuxFindings()) { connection, out, error in
      unsafe Data(customPath.utf8).withSlice {
        unsafe tern_tmux_find(connection, $0, limit, out, error)
      }
    }
    return unsafe TmuxDetection(
      found: TmuxProgram(findings.found),
      customPath: customPath,
      custom: TmuxProgram(findings.custom),
      isInconclusive: !findings.is_conclusive
    )
  }

  /// Opens the shell in a tmux session, or makes the session if it isn't there.
  ///
  /// The session exists from then on. tmux may crash if two things start or end at the same time,
  /// so this and `endTmux` go one after the other, in the order of the calls. If tmux doesn't
  /// answer, those that were waiting for it fail along with the first.
  ///
  /// - Parameters:
  ///   - session: The name of the session.
  ///   - server: The tmux server to look for it on.
  ///   - columns: The width of the terminal in characters.
  ///   - rows: The height of the terminal in characters.
  /// - Returns: The shell. Its `isReturning` says whether the session was there.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server or tmux refuses, tmux doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func openTmux(
    session: String,
    on server: TmuxServer,
    columns: Int,
    rows: Int
  ) async throws -> SSHChannel {
    try await unsafe openChannel(tmux: server) { connection, out, error in
      unsafe server.withTernServer { server in
        unsafe Data(session.utf8).withSlice { session in
          unsafe tern_tmux_open(
            connection,
            server,
            session,
            UInt32(clamping: columns),
            UInt32(clamping: rows),
            out,
            error
          )
        }
      }
    }
  }

  /// The names of all sessions on a tmux server.
  ///
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server or tmux refuses, tmux doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func tmuxSessions(on server: TmuxServer) async throws -> Set<String> {
    let names = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe server.withTernServer { unsafe tern_tmux_sessions(connection, $0, out, error) }
    }
    return Set(unsafe names.takeLines())
  }

  /// Ends tmux sessions and what runs in them.
  ///
  /// - Parameters:
  ///   - sessions: The names of the sessions. Those that aren't there are fine.
  ///   - server: The tmux server that has them.
  ///   - client: A shell in tmux to close first, which has to wait for its turn as well.
  /// - Returns: The names of those that were there.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server or tmux refuses, tmux doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func endTmux(
    sessions: [String],
    on server: TmuxServer,
    leaving client: SSHChannel? = nil
  ) async throws -> Set<String> {
    let names = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe server.withTernServer { server in
        unsafe Data(sessions.joined(separator: "\n").utf8).withSlice { sessions in
          guard let client else {
            return unsafe tern_tmux_end(connection, server, sessions, nil, out, error)
          }
          return unsafe client.handle.use {
            unsafe tern_tmux_end(connection, server, sessions, $0, out, error)
          }
        }
      }
    }
    return Set(unsafe names.takeLines())
  }

  /// Gets ready to close the connection: waits until everything is done that was to start or end in
  /// tmux so far.
  ///
  /// From now on, shells that aren't opening yet fail as if the connection were closed. Sessions
  /// can still be ended, but this doesn't wait for calls that come later.
  func finishTmux() async {
    await unsafe RustTask(handle.use { unsafe tern_tmux_finish($0) }).finish()
  }

  /// Finds out which program has the terminal of a tmux session right now.
  ///
  /// - Parameters:
  ///   - session: The name of the session.
  ///   - server: The tmux server that has it.
  /// - Returns: The shell, or another program by its name.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server or tmux refuses, tmux doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func tmuxOccupant(of session: String, on server: TmuxServer) async throws -> TerminalOccupant {
    let occupant = try await unsafe ask(TernTmuxOccupant()) { connection, out, error in
      unsafe server.withTernServer { server in
        unsafe Data(session.utf8).withSlice {
          unsafe tern_tmux_occupant(connection, server, $0, out, error)
        }
      }
    }
    let program = unsafe occupant.program.takeString()
    return unsafe occupant.is_shell ? .shell : .program(program.isEmpty ? nil : program)
  }

  /// Runs a task on this connection that ends with a value or an error.
  ///
  /// - Parameters:
  ///   - initial: What the result holds until Rust writes it.
  ///   - start: Makes the task, on the caller's actor.
  /// - Returns: What Rust wrote.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server refuses, it or tmux doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func ask<Value>(
    _ initial: Value,
    _ start: (
      _ connection: OpaquePointer,
      _ out: UnsafeMutablePointer<Value>,
      _ error: UnsafeMutablePointer<OpaquePointer?>
    ) -> OpaquePointer?
  ) async throws -> Value {
    do {
      return try await unsafe RustRuntime.value(initial) { out, error in
        unsafe handle.use { unsafe start($0, out, error) }
      }
    } catch let error as RustError {
      throw Self.describe(error, transport: transport)
    }
  }
}

nonisolated extension TmuxServer {
  /// Lends itself to Rust for one call.
  ///
  /// - Parameter body: Makes the call. It must not keep what it gets.
  /// - Returns: What `body` returns.
  fileprivate func withTernServer<Result>(_ body: (TernTmuxServer) -> Result) -> Result {
    unsafe Data(path.utf8).withSlice { path in
      unsafe Data(socket.utf8).withSlice { socket in
        unsafe body(
          TernTmuxServer(
            path: path,
            socket: socket,
            foreground: TerminalStyle.foreground,
            background: TerminalStyle.background,
            check_interval_s: UInt32(clamping: checkInterval),
            history_lines: UInt32(clamping: historyLines)
          )
        )
      }
    }
  }
}

nonisolated extension TmuxProgram {
  /// Takes over what Rust found, or returns nil if that's nothing.
  ///
  /// Call this once: it frees the C struct's buffers.
  fileprivate init?(_ program: TernTmuxProgram) {
    let (path, version) = unsafe (program.path.takeString(), program.version.takeString())
    guard !path.isEmpty else { return nil }
    self.init(path: path, version: version)
  }
}

/// A shell or a command on a connection.
nonisolated final class SSHChannel: Sendable {
  enum Event: Equatable, Sendable {
    /// stdout and stderr, interleaved.
    case output([UInt8])
    /// Replaces everything on screen and in the scrollback.
    ///
    /// The first value is what the terminal has to print for it. `unfinished` is the start of an
    /// escape sequence that the program hasn't finished yet, and has to be the last that goes to
    /// the terminal. `isRedraw` means that the terminal has shown all of the output so far, and
    /// only needs it laid out again. Only from tmux.
    case screen([UInt8], unfinished: [UInt8], isRedraw: Bool)
    /// The row that the cursor is on by now, counted from 0 at the top of the screen, for a
    /// terminal that has become taller.
    ///
    /// Only from tmux.
    case cursorRow(Int)
    /// The program that has the terminal, or nil while that's the shell itself.
    ///
    /// Only from tmux.
    case program(String?)
    /// Nothing comes after this.
    ///
    /// `connectionLost` means that the whole connection went away.
    case closed(exitStatus: Int?, connectionLost: Bool)
  }

  /// The tmux server that keeps the shell running without the channel, if there is one.
  let tmux: TmuxServer?
  fileprivate let handle: RustHandle

  fileprivate init(_ handle: consuming RustHandle, tmux: TmuxServer?) {
    self.handle = handle
    self.tmux = tmux
  }

  /// Whether the shell was in tmux before this channel.
  var isReturning: Bool { unsafe handle.use { unsafe tern_channel_is_returning($0) } }

  /// Waits for the next event, or returns nil if this task is cancelled.
  ///
  /// One read at a time.
  ///
  /// The server may only send as much as gets read here, so a flood of output can't pile up.
  func read() async -> Event? {
    let slot = unsafe Slot(TernChannelEvent())
    guard
      await unsafe RustTask(handle.use { unsafe tern_channel_read($0, slot.pointer) })
        .finishUnlessCancelled()
    else { return nil }
    let event = unsafe slot.value
    // The fields are in a union, so each case may only touch its own.
    switch unsafe event.tag {
    case TernChannelEvent_Output:
      return unsafe .output(event.output.take(Array.init))
    case TernChannelEvent_Screen:
      let screen = unsafe event.screen
      return unsafe .screen(
        screen.output.take(Array.init),
        unfinished: screen.unfinished.take(Array.init),
        isRedraw: screen.is_redraw
      )
    case TernChannelEvent_CursorRow:
      return unsafe .cursorRow(Int(event.cursor_row))
    case TernChannelEvent_Program:
      let name = unsafe event.program.takeString()
      return .program(name.isEmpty ? nil : name)
    default:
      let closed = unsafe event.closed
      return .closed(
        exitStatus: closed.has_exit_status ? Int(closed.exit_status) : nil,
        connectionLost: closed.connection_lost
      )
    }
  }

  /// Queues input.
  ///
  /// It leaves in the order it was written. The channel closes if tens of megabytes of it are
  /// waiting for a program that doesn't read.
  func write(_ bytes: some ContiguousBytes) {
    unsafe bytes.withSlice { bytes in unsafe handle.use { unsafe tern_channel_write($0, bytes) } }
  }

  func resize(columns: Int, rows: Int) {
    unsafe handle.use {
      unsafe tern_channel_resize($0, UInt32(clamping: columns), UInt32(clamping: rows))
    }
  }

  /// Asks for the whole screen, for a terminal that shows it differently than tmux.
  func redraw() { unsafe handle.use { unsafe tern_channel_redraw($0) } }

  /// Closes the channel.
  ///
  /// A read that is waiting ends at once. A shell in tmux keeps running.
  func close() { unsafe handle.use { unsafe tern_channel_close($0) } }
}

/// Passes the server's host key to the app and the app's decision back.
nonisolated private final class HostKeyCheck: Sendable {
  private struct State {
    var hostKey = PresentedHostKey(keyType: "unknown", blob: Data())
    var failure: (any Error)?
  }

  private let validate: @Sendable (PresentedHostKey) async throws -> Void
  private let state = Mutex(State())

  init(_ validate: @escaping @Sendable (PresentedHostKey) async throws -> Void) {
    self.validate = validate
  }

  var hostKey: PresentedHostKey { state.withLock { $0.hostKey } }

  /// Why the app turned the key down.
  var failure: (any Error)? { state.withLock { $0.failure } }

  private func check(_ key: PresentedHostKey, _ reply: OpaquePointer?) {
    state.withLock { $0.hostKey = key }
    nonisolated(unsafe) let reply = unsafe reply
    Task {
      do {
        try await validate(key)
        unsafe tern_host_key_finish(reply, true)
      } catch {
        state.withLock { $0.failure = error }
        unsafe tern_host_key_finish(reply, false)
      }
    }
  }

  func makeTernCheck() -> TernHostKeyCheck {
    unsafe TernHostKeyCheck(object: TernObject(retaining: self), vtable: Self.vtable.pointer)
  }

  private static let vtable = unsafe VTable(
    TernHostKeyCheckVTable(
      check: { ctx, algorithm, blob, reply in
        unsafe TernObject.borrowed(ctx, as: HostKeyCheck.self)
          .check(PresentedHostKey(keyType: algorithm.string, blob: blob.copy), reply)
      },
      release: { unsafe TernObject.release($0) }
    )
  )
}

/// What a command run with `SSHConnection.exec` produced. stdout and stderr are interleaved.
nonisolated struct SSHExecResult: Sendable {
  var output: String
  var exitStatus: Int?
  var truncated: Bool
  var timedOut: Bool
}

/// Collects a command's output, keeping the head and the tail when it gets long.
nonisolated struct OutputCapture {
  private let headLimit: Int
  private let tailLimit: Int
  private var head: [UInt8] = []
  private var tail: [UInt8] = []
  private var dropped = 0

  init(maxBytes: Int) {
    headLimit = maxBytes / 4
    tailLimit = maxBytes - maxBytes / 4
  }

  mutating func append(_ bytes: [UInt8]) {
    let toHead = min(headLimit - head.count, bytes.count)
    head += bytes.prefix(toHead)
    tail += bytes.dropFirst(toHead)
    // Not at every byte over the limit, or each append would move the whole tail.
    if tail.count > tailLimit * 2 { trimTail() }
  }

  private mutating func trimTail() {
    let excess = max(tail.count - tailLimit, 0)
    dropped += excess
    tail.removeFirst(excess)
  }

  func result(exitStatus: Int?) -> SSHExecResult {
    var kept = self
    kept.trimTail()
    let output =
      if kept.dropped == 0 {
        String(decoding: kept.head + kept.tail, as: UTF8.self)
      } else {
        String(decoding: kept.head, as: UTF8.self)
          + "\n… [\(kept.dropped) bytes of output not kept] …\n"
          + String(decoding: kept.tail, as: UTF8.self)
      }
    return SSHExecResult(
      output: output,
      exitStatus: exitStatus,
      truncated: kept.dropped > 0,
      timedOut: false
    )
  }
}
