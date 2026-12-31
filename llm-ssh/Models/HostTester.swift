import Foundation
import Observation
import SwiftData

/// Tries a host's settings from the editor before they're saved: connects once, checks the host
/// key like a real session would, reads the OS and version, and looks for tmux and coding agents.
@Observable
final class HostTester {
  enum State: Equatable {
    case idle
    case testing(String)
    case succeeded(String)
    case failed(String)
  }

  struct Settings {
    var name: String
    var hostname: String
    var port: Int
    var user: String
    var proxyJump: String
    var identity: IdentityRecord?
    var tmuxPath = ""
  }

  /// What a test found on the server, as far as it could be read.
  struct Findings {
    var os: OSDetector.Result?
    var tmux: TmuxDetection?
    /// The programs of coding agents.
    var agents: [FoundProgram]?
  }

  private(set) var state: State = .idle
  var hostKeyPrompt: HostKeyPrompt?

  @ObservationIgnored private var task: Task<Void, Never>?
  /// Counts the tests.
  ///
  /// The host key check runs outside `task`, so it can outlive a cancelled test.
  @ObservationIgnored private var attempt = 0
  @ObservationIgnored private var context: ModelContext?

  var isTesting: Bool {
    if case .testing = state { return true }
    return false
  }

  /// Runs the test, and cancels the one before.
  ///
  /// - Parameters:
  ///   - settings: What to try.
  ///   - context: Has the keys to sign in with, and the host keys that the user trusts.
  ///   - onDetected: Gets what the test found once it could sign in.
  func test(_ settings: Settings, context: ModelContext, onDetected: @escaping (Findings) -> Void) {
    task?.cancel()
    attempt += 1
    // The test before this one takes its question with it.
    answerHostKeyPrompt(trust: false)
    self.context = context
    task = Task { [attempt] in
      await run(settings, attempt: attempt, context: context, onDetected: onDetected)
    }
  }

  func answerHostKeyPrompt(trust: Bool) {
    guard let prompt = hostKeyPrompt else { return }
    hostKeyPrompt = nil
    if trust {
      prompt.continuation.resume()
    } else {
      prompt.continuation.resume(throwing: HostKeyError.rejected)
    }
  }

  private func run(
    _ settings: Settings,
    attempt: Int,
    context: ModelContext,
    onDetected: @escaping (Findings) -> Void
  ) async {
    guard attempt == self.attempt else { return }
    let hostname = settings.hostname
    let name = settings.name.isEmpty ? hostname : settings.name
    let address = settings.port == 22 ? hostname : "\(hostname):\(settings.port)"
    var connection: SSHConnection?
    do {
      guard settings.proxyJump.isEmpty else { throw SSHClientError.proxyJumpUnsupported }
      guard !settings.user.isEmpty else {
        throw SSHClientError.connectFailed("Add a user name first.")
      }
      guard (1...65535).contains(settings.port) else {
        throw SSHClientError.connectFailed("Port must be between 1 and 65535.")
      }
      let identities = (try? context.fetch(FetchDescriptor<IdentityRecord>())) ?? []
      guard
        let identity = settings.identity
          ?? identities.first(where: { $0.isDefault && $0.isAllowed })
      else {
        throw SSHClientError.connectFailed(
          "No key to sign in with. Create or import a key in Keys, or pick one for this host."
        )
      }
      let snapshot = identity.loaderSnapshot
      state = .testing("Unlocking “\(snapshot.name)”…")
      let key = try await Task.detached(priority: .userInitiated) {
        try SSHIdentityLoader.signingKey(for: snapshot, host: name)
      }.value
      try Task.checkCancellation()

      state = .testing("Connecting to \(hostname)…")
      let trustIdentity = HostKeyTrust.identity(host: hostname, port: settings.port)
      connection = try await SSHConnection.connect(
        host: hostname,
        port: settings.port,
        username: settings.user,
        privateKey: key
      ) { [weak self] hostKey in
        guard let self else { throw HostKeyError.rejected }
        try await self.verify(
          hostKey,
          identity: trustIdentity,
          name: name,
          address: address,
          attempt: attempt
        )
      }
      try Task.checkCancellation()

      state = .testing("Reading the OS…")
      let os = try? await connection?.exec(OSDetector.command, timeout: .seconds(15))
      // On its own, since csh and its kin can't read it.
      let tmux = try? await connection?.findTmux(customPath: settings.tmuxPath)
      let agents = try? await connection?.findPrograms(KnownAgent.programs)
      connection?.close()
      guard attempt == self.attempt else { return }
      let findings = Findings(
        os: (os?.output).flatMap(OSDetector.parse),
        tmux: tmux,
        agents: agents
      )
      onDetected(findings)
      state = .succeeded(Self.report(findings, settings: settings))
    } catch {
      connection?.close()
      guard attempt == self.attempt else { return }
      // The server may have hung up while the prompt was open.
      answerHostKeyPrompt(trust: false)
      if case HostKeyError.mismatch? = error as? HostKeyError {
        state = .failed(
          """
          The server's key doesn't match the one Tern saved for \(address). Connect from the host \
          screen to review it.
          """
        )
      } else if case HostKeyError.rejected? = error as? HostKeyError {
        state = .failed("You didn't trust the server's key, so Tern didn't sign in.")
      } else {
        state = .failed(error.localizedDescription)
      }
    }
  }

  /// Says who signed in and what was found.
  static func report(_ findings: Findings, settings: Settings) -> String {
    let tmux = TmuxAvailability(findings.tmux, customPath: settings.tmuxPath).program?.label
    guard let os = findings.os else {
      return "Connected as \(settings.user). Couldn't tell which OS it runs."
        + (tmux.map { " Found \($0)." } ?? "")
    }
    let label = os.family == .other ? os.version : "\(os.family.displayName) \(os.version)"
    let found = [label.trimmingCharacters(in: .whitespaces), tmux].compactMap(\.self)
    return "Connected as \(settings.user). Found \(found.joined(separator: " and "))."
  }

  /// The same trust rules as a session: known keys pass, a changed key fails, a new key asks.
  private func verify(
    _ key: PresentedHostKey,
    identity: String,
    name: String,
    address: String,
    attempt: Int
  ) async throws {
    // Another test started before the key arrived.
    guard attempt == self.attempt else { throw HostKeyError.rejected }
    let descriptor = FetchDescriptor<KnownHostRecord>(
      predicate: #Predicate { $0.identity == identity }
    )
    let stored = ((try? context?.fetch(descriptor)) ?? []).map(\.presentedKey)
    switch HostKeyTrust.evaluate(presented: key, stored: stored) {
    case .trusted:
      return
    case .changed(let old):
      throw HostKeyError.mismatch(stored: old, presented: key)
    case .unknown:
      state = .testing("Waiting for you to check the host key…")
      try await withCheckedThrowingContinuation { continuation in
        hostKeyPrompt = HostKeyPrompt(
          hostName: name,
          address: address,
          key: key,
          continuation: continuation
        )
      }
      context?.insert(KnownHostRecord(identity: identity, key: key))
      try? context?.save()
      guard attempt == self.attempt else { throw HostKeyError.rejected }
      state = .testing("Signing in…")
    }
  }
}
