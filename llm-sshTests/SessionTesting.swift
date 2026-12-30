import Foundation
import SwiftData
import Testing

@testable import llm_ssh

/// A suite about a session with the test server and the shells in its tabs.
protocol SessionTesting {
  var context: ModelContext { get }
  var session: ShellSession { get }
  /// The Keychain account of the key that signs in.
  var account: String { get }
}

struct TookTooLong: Error { var waitingFor: Comment }

extension SessionTesting {
  /// Makes a database with a key and a host that signs in with it, and a session for the host.
  ///
  /// - Parameters:
  ///   - isPersistent: Whether the host's tabs run in tmux.
  ///   - tmuxSocket: The name of the tmux server that they run on.
  /// - Returns: The database, the session, and the Keychain account of the key.
  /// - Throws: `TestServer.Missing` if there's no key for the test server, or an error from reading
  ///   the key, the Keychain or SwiftData.
  static func makeSession(
    isPersistent: Bool,
    tmuxSocket: String = "tern-test"
  ) throws -> (ModelContext, ShellSession, account: String) {
    let container = try ModelContainer(
      for: Schema(AppSchema.models),
      configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let context = ModelContext(container)
    let stored = try KeyStore.importKey(try TestServer.parsedKey(), requireUserPresence: false)
    let identity = IdentityRecord(
      name: "integration",
      kind: stored.kind,
      keyBits: stored.bits,
      publicKeyBlob: stored.publicBlob,
      keychainAccount: stored.account,
      requiresUserPresence: false,
      wasImported: true
    )
    identity.isDefault = true
    context.insert(identity)
    let host = HostRecord(
      name: "box",
      hostname: TestServer.host,
      user: TestServer.user,
      port: TestServer.port ?? 22
    )
    host.usesPersistentSessions = isPersistent
    context.insert(host)
    try context.save()
    let session = ShellSession(host: host, context: context, tmuxSocket: tmuxSocket)
    return (context, session, stored.account)
  }

  /// Runs the test, then hangs up and forgets the key.
  ///
  /// - Parameters:
  ///   - session: The session to hang up, or nil for the suite's own.
  ///   - test: The test to run.
  /// - Throws: What `test` throws.
  func run(_ session: ShellSession? = nil, _ test: () async throws -> Void) async throws {
    let session = session ?? self.session
    defer {
      session.disconnect()
      KeyStore.deleteKey(account: account)
    }
    try await test()
  }

  /// Waits until something is the case.
  ///
  /// - Parameters:
  ///   - what: What it waits for, for the message if it takes too long.
  ///   - limit: How long that may take. CI's runner is sometimes so busy that a shell needs more
  ///     than 10 seconds to start.
  ///   - isDone: Whether it's there.
  /// - Throws: `TookTooLong` if it doesn't come.
  func wait(
    for what: Comment,
    limit: Duration = .seconds(30),
    until isDone: () -> Bool
  ) async throws {
    let start = ContinuousClock.now
    while !isDone() {
      guard ContinuousClock.now - start < limit else { throw TookTooLong(waitingFor: what) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Connects, saying yes to the host key if asked.
  ///
  /// - Parameter session: The session to connect, or nil for the suite's own.
  /// - Throws: `TookTooLong`, or an `ExpectationFailedError` if it doesn't get a connection.
  func connect(_ session: ShellSession? = nil) async throws {
    let session = session ?? self.session
    var isDone = false
    Task {
      await session.connect()
      isDone = true
    }
    try await wait(for: "the connection", limit: .seconds(30)) {
      session.answerHostKeyPrompt(trust: true)
      return isDone
    }
    try #require(session.phase == .connected, "\(session.phase)")
  }

  /// What the terminal view does with the keyboard's input.
  ///
  /// - Parameters:
  ///   - text: The input, with `\r` for Return.
  ///   - tab: The tab that has the keyboard.
  func type(_ text: String, in tab: ShellTab) {
    tab.send(source: tab.terminalView, data: Array(text.utf8)[...])
  }

  func waitForScreen(
    _ tab: ShellTab,
    toShow text: String,
    limit: Duration = .seconds(30)
  ) async throws {
    do {
      try await wait(for: "\(text) on screen", limit: limit) {
        lines(of: tab).contains { $0.hasPrefix(text) }
      }
    } catch {
      Issue.record("The screen has: \(tab.recentText(lines: 40).debugDescription)")
      throw error
    }
  }

  func lines(of tab: ShellTab) -> [String] {
    tab.recentText(lines: 600).components(separatedBy: "\n")
  }

  func isLost(_ session: ShellSession) -> Bool {
    if case .lost = session.phase { true } else { false }
  }
}
