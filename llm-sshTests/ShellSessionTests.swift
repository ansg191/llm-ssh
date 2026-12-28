import Foundation
import SwiftData
import SwiftTerm
import SwiftUI
import Testing

@testable import llm_ssh

/// The terminal end to end, without its screen: the session, its tabs and a real shell.
@Suite(
  "Terminal sessions",
  .serialized,
  .enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server")
)
struct ShellSessionTests {
  private let context: ModelContext
  private let session: ShellSession
  private let account: String

  init() throws {
    let container = try ModelContainer(
      for: Schema(AppSchema.models),
      configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    context = ModelContext(container)
    let stored = try KeyStore.importKey(try TestServer.parsedKey(), requireUserPresence: false)
    account = stored.account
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
    context.insert(host)
    try context.save()
    session = ShellSession(host: host, context: context)
  }

  /// Runs the test, then hangs up and forgets the key.
  private func run(
    _ session: ShellSession? = nil,
    _ test: () async throws -> Void
  ) async throws {
    let session = session ?? self.session
    defer {
      session.disconnect()
      KeyStore.deleteKey(account: account)
    }
    try await test()
  }

  private struct TookTooLong: Error { var waitingFor: Comment }

  private func wait(
    for what: Comment,
    limit: Duration = .seconds(10),
    until isDone: () -> Bool
  ) async throws {
    let start = ContinuousClock.now
    while !isDone() {
      guard ContinuousClock.now - start < limit else { throw TookTooLong(waitingFor: what) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Connects, saying yes to the host key if asked.
  private func connect(_ session: ShellSession? = nil) async throws {
    let session = session ?? self.session
    var isDone = false
    Task {
      await session.connect()
      isDone = true
    }
    try await wait(for: "the connection") {
      session.answerHostKeyPrompt(trust: true)
      return isDone
    }
    try #require(session.phase == .connected, "\(session.phase)")
  }

  /// What the terminal view does with the keyboard's input.
  private func type(_ text: String, in tab: ShellTab) {
    tab.send(source: tab.terminalView, data: Array(text.utf8)[...])
  }

  private func waitForScreen(
    _ tab: ShellTab,
    toShow text: String,
    limit: Duration = .seconds(10)
  ) async throws {
    try await wait(for: "\(text) on screen", limit: limit) {
      tab.recentText(lines: 200).components(separatedBy: "\n").contains { $0.hasPrefix(text) }
    }
  }

  @Test func showsAShell() async throws {
    try await run {
      try await connect()
      #expect(session.keyExchange?.isPostQuantum == true)
      #expect(session.hostKeyFingerprint?.hasPrefix("SHA256:") == true)
      let tab = try #require(session.selectedTab)
      // The answer isn't in what was typed, so an echo can't pass for it.
      type("echo answer-$((6*7))\r", in: tab)
      try await waitForScreen(tab, toShow: "answer-42")
      // The server knows the size of the terminal, also after it changes.
      type("stty size\r", in: tab)
      try await waitForScreen(tab, toShow: "\(tab.rows) \(tab.columns)")
      tab.sizeChanged(source: tab.terminalView, newCols: 57, newRows: 21)
      type("stty size\r", in: tab)
      try await waitForScreen(tab, toShow: "21 57")
    }
  }

  @Test func givesEachTabItsOwnShell() async throws {
    try await run {
      try await connect()
      let first = try #require(session.selectedTab)
      session.newTab()
      let second = try #require(session.selectedTab)
      #expect(second.id != first.id)
      try await wait(for: "the second shell") { second.isRunning }
      type("here=second; echo is-$here\r", in: second)
      try await waitForScreen(second, toShow: "is-second")
      type("echo is-${here:-first}\r", in: first)
      try await waitForScreen(first, toShow: "is-first")

      session.close(second)
      #expect(session.tabs.map(\.id) == [first.id])
      type("echo still-$((1+1))\r", in: first)
      try await waitForScreen(first, toShow: "still-2")
      // The last shell to exit ends the session.
      type("exit 7\r", in: first)
      try await wait(for: "the end") { !session.isLive }
      #expect(session.phase == .disconnected("The shell exited with status 7."))
      #expect(first.recentText(lines: 200).contains("[process exited with status 7]"))
    }
  }

  /// The server may only send what has been shown, so nothing has piled up in front of the prompt.
  @Test func stopsAFloodWithControlC() async throws {
    try await run {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("yes flood\r", in: tab)
      try await waitForScreen(tab, toShow: "flood")
      try await Task.sleep(for: .milliseconds(500))
      type("\u{3}", in: tab)
      type("echo quiet-$((2+2))\r", in: tab)
      try await waitForScreen(tab, toShow: "quiet-4", limit: .seconds(3))
    }
  }

  @Test func noticesALostConnectionAndReconnects() async throws {
    try await run {
      try await connect()
      let tab = try #require(session.selectedTab)
      #expect(await session.checkAlive())
      // The shell's parent is this connection's sshd.
      type("kill -9 $PPID\r", in: tab)
      try await wait(for: "the loss") { !session.isLive }
      #expect(isLost(session))
      #expect(!tab.isRunning)
      #expect(tab.recentText(lines: 200).contains("[disconnected]"))
      #expect(await !session.checkAlive())

      // The same tab goes on, and the host key is known by now.
      try await connect()
      #expect(session.tabs.map(\.id) == [tab.id])
      type("echo back-$((3+4))\r", in: tab)
      try await waitForScreen(tab, toShow: "back-7")
      #expect(try context.fetchCount(FetchDescriptor<KnownHostRecord>()) == 1)
    }
  }

  /// The app may only hold off suspension while it's away and a session is live.
  @Test func holdsBackgroundTimeForALiveSession() async throws {
    let system = FakeBackgroundTime()
    let model = AppModel(
      settings: AppSettings(),
      context: context,
      backgroundHold: system.makeHold()
    )
    let host = try #require(try context.fetch(FetchDescriptor<HostRecord>()).first)
    let session = model.shellSession(for: host)
    try await run(session) {
      model.scenePhaseChanged(to: .inactive)
      #expect(!system.isHeld)
      model.scenePhaseChanged(to: .active)

      try await connect(session)
      #expect(!system.isHeld)
      model.scenePhaseChanged(to: .inactive)
      #expect(system.isHeld)
      model.scenePhaseChanged(to: .background)
      #expect(system.begun == 1)
      model.scenePhaseChanged(to: .inactive)
      model.scenePhaseChanged(to: .active)
      #expect(!system.isHeld)

      // The session ends while the app is away.
      model.scenePhaseChanged(to: .background)
      #expect(system.isHeld)
      let tab = try #require(session.selectedTab)
      type("exit\r", in: tab)
      try await wait(for: "the end") { !session.isLive }
      #expect(!system.isHeld)
      #expect(system.begun == 2)
    }
  }

  /// The app's model and its session with the host.
  private func modelAndSession() throws -> (AppModel, ShellSession) {
    let model = AppModel(
      settings: AppSettings(),
      context: context,
      backgroundHold: FakeBackgroundTime().makeHold()
    )
    let host = try #require(try context.fetch(FetchDescriptor<HostRecord>()).first)
    return (model, model.shellSession(for: host))
  }

  private func isLost(_ session: ShellSession) -> Bool {
    if case .lost = session.phase { true } else { false }
  }

  /// Drops the connection while the app is in the background, and waits until Tern has noticed.
  private func lose(_ session: ShellSession, of model: AppModel) async throws {
    model.scenePhaseChanged(to: .background)
    // The shell's parent is this connection's sshd.
    type("kill -9 $PPID\r", in: try #require(session.selectedTab))
    try await wait(for: "the loss") { !session.isLive }
    #expect(isLost(session))
  }

  /// Brings the app back, and gives a reconnect that mustn't happen the time to show.
  private func returnExpectingNoReconnect(to session: ShellSession, of model: AppModel) async throws
  {
    let phase = session.phase
    model.scenePhaseChanged(to: .active)
    try await Task.sleep(for: .milliseconds(500))
    #expect(session.phase == phase)
  }

  @Test func reconnectsOnReturnAfterALoss() async throws {
    let (model, session) = try modelAndSession()
    try await run(session) {
      try await connect(session)
      let tab = try #require(session.selectedTab)
      type("echo before-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "before-2")
      // Something has the whole screen, as vim would.
      type("printf '\\033[?1049h'\r", in: tab)
      try await wait(for: "the full screen") {
        tab.terminalView.getTerminal().isCurrentBufferAlternate
      }
      try await lose(session, of: model)

      model.scenePhaseChanged(to: .active)
      try await wait(for: "the new connection") { session.phase == .connected }
      #expect(session.tabs.map(\.id) == [tab.id])
      type("echo after-$((2+2))\r", in: tab)
      try await waitForScreen(tab, toShow: "after-4")
      let lines = tab.recentText(lines: 200).components(separatedBy: "\n")
      let old = try #require(lines.firstIndex { $0.hasPrefix("before-2") })
      let mark = try #require(lines.firstIndex { $0.hasPrefix("[new shell]") })
      let new = try #require(lines.firstIndex { $0.hasPrefix("after-4") })
      #expect(old < mark && mark < new)
    }
  }

  /// A dead connection can look alive until the app is back and asks the server.
  @Test func reconnectsWhenTheLossShowsOnlyOnReturn() async throws {
    let (model, session) = try modelAndSession()
    try await run(session) {
      try await connect(session)
      let tab = try #require(session.selectedTab)
      model.scenePhaseChanged(to: .background)
      // This connection's sshd stops answering, and goes away for good later.
      type("(sleep 20; kill -9 $PPID) & kill -STOP $PPID\r", in: tab)
      try await Task.sleep(for: .seconds(1))
      #expect(session.phase == .connected)

      model.scenePhaseChanged(to: .active)
      try await wait(for: "the loss", limit: .seconds(15)) { session.phase != .connected }
      try await wait(for: "the new connection") { session.phase == .connected }
      type("echo back-$((3+4))\r", in: tab)
      try await waitForScreen(tab, toShow: "back-7")
    }
  }

  /// Opening Tern mustn't bring up Face ID by itself.
  @Test func leavesReconnectingToTheUserWhenTheKeyNeedsThem() async throws {
    let (model, session) = try modelAndSession()
    try await run(session) {
      try await connect(session)
      // The host has no key of its own, so this is about the default one.
      let identity = try #require(try context.fetch(FetchDescriptor<IdentityRecord>()).first)
      identity.requiresUserPresence = true
      try await lose(session, of: model)
      try await returnExpectingNoReconnect(to: session, of: model)
      // The banner's button still works.
      try await connect(session)
    }
  }

  @Test func staysClosedOnReturnAfterItEnded() async throws {
    let (model, session) = try modelAndSession()
    try await run(session) {
      try await connect(session)
      model.scenePhaseChanged(to: .background)
      type("exit 0\r", in: try #require(session.selectedTab))
      try await wait(for: "the end") { !session.isLive }
      #expect(session.phase == .disconnected("The shell exited with status 0."))
      try await returnExpectingNoReconnect(to: session, of: model)

      try await connect(session)
      session.disconnect()
      model.scenePhaseChanged(to: .background)
      try await returnExpectingNoReconnect(to: session, of: model)
    }
  }

  @Test func triesOnlyOnceOnReturn() async throws {
    let (model, session) = try modelAndSession()
    try await run(session) {
      try await connect(session)
      try await lose(session, of: model)
      let host = try #require(try context.fetch(FetchDescriptor<HostRecord>()).first)
      let user = host.user
      host.user = ""
      model.scenePhaseChanged(to: .active)
      try await wait(for: "the failure") {
        if case .failed = session.phase { true } else { false }
      }
      // It would work now, but it isn't tried again.
      host.user = user
      model.scenePhaseChanged(to: .background)
      try await returnExpectingNoReconnect(to: session, of: model)
    }
  }

  /// Someone in the middle could offer another type of key than the one that's known, to be met
  /// with the harmless question of a first connection.
  @Test func warnsWhenAKnownServerShowsAnotherTypeOfKey() async throws {
    try await run {
      let identity = HostKeyTrust.identity(host: TestServer.host, port: TestServer.port ?? 22)
      for (type, byte) in [("ssh-rsa", 1 as UInt8), ("ecdsa-sha2-nistp521", 2)] {
        context.insert(
          KnownHostRecord(
            identity: identity,
            key: PresentedHostKey(keyType: type, blob: Data([byte]))
          )
        )
      }
      try context.save()

      Task { await session.connect() }
      try await wait(for: "the warning") {
        session.hostKeyChange != nil || session.hostKeyPrompt != nil
      }
      #expect(session.hostKeyPrompt == nil)
      guard case .failed = session.phase else {
        Issue.record("\(session.phase)")
        return
      }
      let change = try #require(session.hostKeyChange)

      // Trusting the new key forgets all the old ones.
      await session.replaceHostKey(change)
      #expect(session.phase == .connected)
      let known = try context.fetch(FetchDescriptor<KnownHostRecord>()).map(\.presentedKey)
      #expect(known == [change.presented])
    }
  }

  /// Stopping a task that is still connecting is no failure to show.
  @Test func goesIdleWhenItsTaskIsCancelled() async throws {
    try await run {
      let attempt = Task { await session.connect() }
      try await wait(for: "the question") { session.hostKeyPrompt != nil }
      attempt.cancel()
      await attempt.value
      #expect(session.phase == .idle)
      #expect(session.hostKeyPrompt == nil)
      try await connect()
    }
  }

  /// Going back before the server has shown its host key.
  ///
  /// The question must not come up later.
  @Test func disconnectsBeforeTheHostKeyArrives() async throws {
    try await run {
      var isDone = false
      Task {
        await session.connect()
        isDone = true
      }
      while session.phase != .connecting("Connecting to \(TestServer.host)…") {
        await Task.yield()
      }
      session.disconnect()
      try await wait(for: "the attempt to end") { isDone || session.hostKeyPrompt != nil }
      #expect(session.phase == .idle)
      #expect(session.hostKeyPrompt == nil)
      try await connect()
    }
  }

  /// Going back while the host key question is open.
  @Test func disconnectsDuringTheHostKeyQuestion() async throws {
    try await run {
      let attempt = Task { await session.connect() }
      try await wait(for: "the question") { session.hostKeyPrompt != nil }
      session.disconnect()
      await attempt.value
      #expect(session.phase == .idle)
      #expect(session.hostKeyPrompt == nil)
      #expect(try context.fetchCount(FetchDescriptor<KnownHostRecord>()) == 0)
      // And it isn't stuck.
      try await connect()
    }
  }

  /// Output that was still waiting to be shown belongs to the connection that's gone.
  @Test func showsNothingMoreAfterDisconnecting() async throws {
    try await run {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("yes flood\r", in: tab)
      try await waitForScreen(tab, toShow: "flood")
      session.disconnect()
      tab.note("end")
      try await Task.sleep(for: .milliseconds(300))
      #expect(tab.recentText(lines: 1) == "[end]")
    }
  }

  /// A tab can go before its shell arrives.
  ///
  /// The shell must not stay behind on the server.
  @Test func closesATabWhoseShellIsStillOpening() async throws {
    try await run {
      try await connect()
      session.newTab()
      let early = try #require(session.selectedTab)
      session.close(early)
      // The server opens shells in order, so by the time this one is up, the first has come too.
      session.newTab()
      let next = try #require(session.selectedTab)
      try await wait(for: "the next shell") { next.isRunning }
      try await Task.sleep(for: .milliseconds(200))
      #expect(!early.isRunning)
      #expect(session.phase == .connected)
    }
  }
}
