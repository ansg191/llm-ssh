import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import llm_ssh

#if os(iOS)
  import UIKit
#endif

/// Sessions with a coding agent end to end: TestSupport/sshd/acp-agent, which runs on the test
/// server and does what the messages say.
@Suite(
  "Coding agents",
  .serialized,
  .enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"),
  .enabled(if: TestServer.agentPath != nil, "The test server has no agent")
)
struct AgentSessionTests: SessionTesting {
  let context: ModelContext
  let session: ShellSession
  let account: String
  private let model: AppModel
  private let host: HostRecord
  private let tmux = TmuxTestServer()

  init() throws {
    (context, _, account) = try Self.makeSession(isPersistent: TestServer.hasTmux)
    model = AppModel(settings: AppSettings(), context: context)
    host = try #require(try context.fetch(FetchDescriptor<HostRecord>()).first)
    session = model.shellSession(for: host)
    session.tmuxSocket = tmux.socket
    host.agents.add(name: "tester", command: try #require(TestServer.agentPath))
  }

  // MARK: Helpers

  /// Runs the test, then stops all agents that it started.
  ///
  /// - Parameter test: The test to run.
  /// - Throws: What `test` throws, or else why the agents couldn't be stopped.
  private func runWithAgents(_ test: () async throws -> Void) async throws {
    try await run {
      do {
        try await test()
      } catch {
        try? await stopAgents()
        throw error
      }
      try await stopAgents()
    }
  }

  private func stopAgents() async throws {
    // Otherwise Tern sees its agents disappear, and starts them again.
    session.disconnect()
    let records = try context.fetch(FetchDescriptor<AgentSessionRecord>())
    let started =
      Array(session.usedHolderIDs) + records.map(\.holderID).filter { !$0.isEmpty }
      + host.agents.leftovers.map(\.holderID)
    let connection = try await TestServer.connect()
    defer { connection.close() }
    try await connection.stopAgents(started)
    guard TestServer.hasTmux else { return }
    var agents = tmux
    agents.socket = tmux.socket + "-agents"
    try await agents.end()
    try await tmux.end()
  }

  /// Waits, and trusts the server meanwhile.
  ///
  /// - Parameters:
  ///   - what: What it waits for, for the message if it takes too long.
  ///   - isDone: Whether it's there.
  /// - Throws: `TookTooLong` if it doesn't come.
  private func wait(for what: Comment, until isDone: () -> Bool) async throws {
    try await wait(for: what, limit: .seconds(25)) {
      session.answerHostKeyPrompt(trust: true)
      return isDone()
    }
  }

  /// Starts an agent as the sheet for a new session does.
  ///
  /// - Returns: The draft, once the agent has listed its saved sessions.
  /// - Throws: `TookTooLong`, or an `ExpectationFailedError` if the host has no agent.
  private func makeDraft() async throws -> AgentSession {
    let agent = try #require(host.enabledAgents.first)
    model.draftAgentSession(with: agent, on: host)
    let draft = try #require(model.agentDraft)
    try await wait(for: "the agent's saved sessions") { draft.hasAllSavedSessions }
    return draft
  }

  private func makeAgent() async throws -> AgentSession {
    let draft = try await makeDraft()
    try await model.startAgentSession(in: "~")
    try await wait(for: "the new session") { draft.state.phase == .ready }
    return draft
  }

  private func lose() async throws {
    Task {
      // The parent of a command without a time limit is this connection's sshd.
      try? await session.exec("kill -9 $PPID", timeLimit: 0)
    }
    try await wait(for: "the loss") { !session.isLive }
    #expect(isLost(session))
  }

  /// What was said, without what the agent did.
  private func words(of agent: AgentSession) -> [String] {
    agent.items.compactMap { item in
      switch item.content {
      case .user(let text): "> \(text)"
      case .agent(let text): text
      default: nil
      }
    }
  }

  /// Returns whether an agent is on the server.
  ///
  /// - Parameter holderID: What it was started as.
  /// - Returns: Whether the server lists it.
  /// - Throws: An error if the test server can't be reached.
  private func isRunning(_ holderID: String) async throws -> Bool {
    let connection = try await TestServer.connect()
    defer { connection.close() }
    return try await connection.agents().contains { $0.id == holderID }
  }

  /// Waits until an agent has ended its first turn, whether or not Tern is there to see it.
  ///
  /// - Parameter holderID: What the agent was started as.
  /// - Throws: An error if the test server can't be reached, or an `ExpectationFailedError` if the
  ///   turn takes too long.
  private func waitForEndOfTurn(of holderID: String) async throws {
    let connection = try await TestServer.connect()
    defer { connection.close() }
    let output = "${XDG_STATE_HOME:-$HOME/.local/state}/tern/agents/\(holderID)/out"
    let look =
      "for i in $(seq 60); do grep -q end_turn \"\(output)\" && exit; sleep 0.5; done; exit 1"
    let result = try await connection.exec(look)
    try #require(result.exitStatus == 0, "\(result.output)")
  }

  /// Ends the channel to an agent, and leaves the agent and the connection alone.
  ///
  /// - Parameter holderID: What the agent was started as.
  /// - Throws: An error if the test server can't be reached.
  private func cutChannel(to holderID: String) async throws {
    let connection = try await TestServer.connect()
    defer { connection.close() }
    // The parent of what reads the agent's output is the script at the other end of the channel.
    // Only `tail` itself: the script mentions it too, and its parent is the whole connection.
    let processes = "(ps -A -o ppid,args 2>/dev/null || ps -o ppid,args)"
    let find = "\(processes) | awk '$2 ~ /(^|\\/)tail$/ && /\(holderID)/ { print $1 }'"
    let result = try await connection.exec("p=$(\(find)); pkill -P $p; kill $p")
    try #require(result.exitStatus == 0, "\(result.output)")
  }

  /// Closes the only tab, which leaves the connection to the agents.
  private func closeOnlyTab() async throws {
    session.openTabs()
    try await wait(for: "a shell") { session.selectedTab?.isRunning == true }
    session.close(try #require(session.selectedTab))
    #expect(session.phase == .connected)
    #expect(session.reasonWithoutTerminal != nil)
  }

  private func isWaiting(_ agent: AgentSession) -> Bool {
    agent.state.phase == .needsYou && agent.permissions.count == 1
  }

  // MARK: Tests

  @Test("A new session answers, one message after the other")
  func talks() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      #expect(model.agentDraft == nil)
      #expect(model.agentPath == [agent.id])
      #expect(session.tabs.isEmpty)
      agent.send("One")
      agent.send("Two")
      #expect(agent.queue.map(\.text) == ["Two"])
      try await wait(for: "both answers") { words(of: agent).count == 4 }
      #expect(words(of: agent) == ["> One", "You said: One", "> Two", "You said: Two"])
      try await wait(for: "the end of the turn") { agent.state.phase == .ready }
      #expect(agent.usage == AgentUsage(used: 38_000, size: 200_000))

      let record = try #require(try context.fetch(FetchDescriptor<AgentSessionRecord>()).first)
      #expect(record.title == "One")
      #expect(record.phase == .ready)
      #expect(record.folder.hasPrefix("/"))
      #expect(record.sessionID == agent.currentSessionID)
      #expect(record.isKept == TestServer.hasTmux)
      #expect(host.agents.folders == [record.folder])
      #expect(host.agents.leftovers.isEmpty)
    }
  }

  @Test("An option changes when the user picks another value")
  func changesOptions() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let mode = try #require(agent.options.first)
      #expect(mode.valueName == "Build")
      agent.set(mode, to: "plan")
      try await wait(for: "the other mode") { agent.options.first?.valueName == "Plan" }
    }
  }

  @Test("The agent waits for the user's answer, and hears it")
  func asks() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("ask")
      try await wait(for: "the question") { isWaiting(agent) }
      #expect(agent.record?.phase == .needsYou)
      #expect(agent.record?.preview == "Wants to run make test")
      let permission = agent.permissions[0]
      agent.answer(permission, with: permission.options[0])
      #expect(agent.permissions.isEmpty)
      try await wait(for: "the end of the turn") { agent.state.phase == .ready }
      #expect(words(of: agent).last == "The answer was once.")

      // This agent's next question has the same ID.
      agent.send("ask")
      try await wait(for: "the next question") { isWaiting(agent) }
      let next = agent.permissions[0]
      agent.answer(next, with: next.options[2])
      try await wait(for: "the end of the turn") { agent.state.phase == .ready }
      #expect(words(of: agent).last == "The answer was no.")
    }
  }

  @Test("Stop ends the turn")
  func cancels() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("wait")
      try await wait(for: "the agent to work") { words(of: agent).last == "Waiting." }
      agent.cancel()
      try await wait(for: "the end of the turn") { agent.state.phase == .ready }
      #expect(agent.items.last?.content == .stopped(.cancelled))
    }
  }

  @Test("An agent in tmux goes on without a connection", .enabled(if: TestServer.hasTmux))
  func survivesDrop() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let holderID = try #require(agent.record?.holderID)
      agent.send("slow")
      try await wait(for: "the agent to work") { agent.state.phase == .working }
      try await lose()
      try await wait(for: "the agent to notice") { !agent.isAttached }
      guard case .interrupted(.lost) = agent.link else {
        Issue.record("The link is \(agent.link)")
        return
      }
      try await waitForEndOfTurn(of: holderID)
      await session.connect(openTerminal: false)
      try await wait(for: "the agent to be back") {
        agent.isAttached && agent.state.phase == .ready
      }
      #expect(words(of: agent) == ["> slow", "1 2 3 "])
      #expect(agent.record?.holderID == holderID)
      #expect(agent.notice?.text == "Reconnected. tester finished while you were away.")
      #expect(agent.finishedAt != nil)
    }
  }

  @Test("A question is still there after a drop", .enabled(if: TestServer.hasTmux))
  func keepsQuestion() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("ask")
      try await wait(for: "the question") { isWaiting(agent) }
      try await lose()
      try await wait(for: "the agent to notice") { !agent.isAttached }
      await session.connect(openTerminal: false)
      try await wait(for: "the question again") { agent.isAttached && isWaiting(agent) }
      let permission = try #require(agent.permissions.first)
      let reject = try #require(permission.options.first { $0.kind == .rejectOnce })
      agent.answer(permission, with: reject)
      try await wait(for: "the end of the turn") { agent.state.phase == .ready }
      #expect(words(of: agent) == ["> ask", "The answer was no."])
    }
  }

  @Test("After a new start of Tern the conversation is there", .enabled(if: TestServer.hasTmux))
  func comesBackAfterRelaunch() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("Hello")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }
      let record = try #require(agent.record)
      await agent.letGo()

      let other = AppModel(settings: AppSettings(), context: context)
      other.shellSession(for: host).tmuxSocket = tmux.socket
      other.openAgentSession(record)
      let same = try #require(other.agentSession(for: record))
      try await wait(for: "the conversation") { same.isAttached && same.state.phase == .ready }
      #expect(words(of: same) == ["> Hello", "You said: Hello"])
      #expect(same.displayTitle == "Hello")
      same.send("slow")
      same.send("Again")
      #expect(record.messages.map(\.text) == ["slow", "Again"], "neither may have arrived")
      #expect(same.queue.map(\.text) == ["Again"])
      try await wait(for: "a sign of the first") { record.messages.map(\.text) == ["Again"] }
      try await wait(for: "the answer") { words(of: same).last == "You said: Again" }
      #expect(record.messages.isEmpty)
      await same.letGo()
      other.shellSession(for: host).disconnect()
    }
  }

  @Test(
    "After a new start of Tern, a message is sent if it didn't arrive, and only then",
    .enabled(if: TestServer.hasTmux)
  )
  func sendsWhatWasOnItsWay() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let record = try #require(agent.record)
      agent.send("One")
      let arrived = try #require(record.messages.first)
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }
      #expect(record.messages.isEmpty)
      await agent.letGo()
      // As if Tern had ended before it heard of the first, and before the second left the phone.
      record.messages = [arrived, AgentMessage(text: "Two")]

      let other = AppModel(settings: AppSettings(), context: context)
      other.shellSession(for: host).tmuxSocket = tmux.socket
      other.openAgentSession(record)
      let same = try #require(other.agentSession(for: record))
      try await wait(for: "the answer") {
        same.state.phase == .ready && words(of: same).last == "You said: Two"
      }
      #expect(words(of: same) == ["> One", "You said: One", "> Two", "You said: Two"])
      #expect(record.messages.isEmpty)
      await same.letGo()
      other.shellSession(for: host).disconnect()
    }
  }

  @Test("Only the last Tern that attached talks to an agent", .enabled(if: TestServer.hasTmux))
  func movesToAnotherDevice() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let record = try #require(agent.record)
      agent.send("One")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }

      let other = AppModel(settings: AppSettings(), context: context)
      other.shellSession(for: host).tmuxSocket = tmux.socket
      other.openAgentSession(record)
      let same = try #require(other.agentSession(for: record))
      try await wait(for: "the first to notice") { agent.link == .interrupted(.taken) }
      try await wait(for: "the conversation") { same.isAttached && same.state.phase == .ready }
      same.send("Two")
      try await wait(for: "the answer") {
        same.state.phase == .ready && words(of: same).last == "You said: Two"
      }
      #expect(agent.link == .interrupted(.taken), "it stays that way until the user wants it back")

      agent.open()
      try await wait(for: "the other to notice") { same.link == .interrupted(.taken) }
      try await wait(for: "the rest") { words(of: agent).count == 4 }
      #expect(words(of: agent) == ["> One", "You said: One", "> Two", "You said: Two"])
      other.shellSession(for: host).disconnect()
    }
  }

  @Test(
    "What another Tern says before this one has noticed it is in order as well",
    .enabled(if: TestServer.hasTmux)
  )
  func startsOverAfterAnotherDevice() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let record = try #require(agent.record)
      agent.send("One")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }

      let other = AppModel(settings: AppSettings(), context: context)
      other.shellSession(for: host).tmuxSocket = tmux.socket
      other.openAgentSession(record)
      let same = try #require(other.agentSession(for: record))
      // The server only looks once a second whether somebody else is there.
      try await wait(for: "the conversation") { same.isAttached && same.state.phase == .ready }
      same.send("Two")
      try await wait(for: "the answer") {
        same.state.phase == .ready && words(of: same).last == "You said: Two"
      }
      try await wait(for: "the first to notice") { agent.link == .interrupted(.taken) }

      agent.open()
      try await wait(for: "the whole conversation") {
        agent.isAttached && agent.state.phase == .ready && words(of: agent).count == 4
      }
      #expect(words(of: agent) == ["> One", "You said: One", "> Two", "You said: Two"])
      agent.send("Three")
      try await wait(for: "the next answer") { words(of: agent).last == "You said: Three" }
      other.shellSession(for: host).disconnect()
    }
  }

  #if os(iOS)
    @Test("The end of the conversation stays on the screen")
    func staysAtTheEnd() async throws {
      try await runWithAgents {
        let agent = try await makeAgent()
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let watcher = ScrollWatcher(
          NavigationStack { AgentSessionView(session: agent) }.environment(model),
          in: try #require(scenes.first)
        )
        defer { watcher.close() }
        try await wait(for: "the screen") { watcher.scrollView != nil }
        let long = (1...60).map { "word \($0)" }.joined(separator: " ")
        for message in ["Hello", "think", long, long, long, "slow", "think"] {
          watcher.step = "typing \(message.prefix(6))"
          watcher.startTyping()
          try await Task.sleep(for: .milliseconds(600))
          watcher.step = "sending \(message.prefix(6))"
          let count = agent.items.count
          agent.send(message)
          watcher.stopTyping()
          try await wait(for: "the answer") {
            agent.state.phase == .ready && agent.items.count > count + 1
          }
          try await Task.sleep(for: .milliseconds(400))
        }
        let scrollView = try #require(watcher.scrollView)
        #expect(
          scrollView.contentSize.height > scrollView.bounds.height,
          "there's enough to scroll"
        )
        #expect(watcher.frameCount > 0)
        #expect(watcher.misses.isEmpty)
      }
    }
  #endif

  @Test("Without tmux, the session goes on in a new agent")
  func loadsAfterDrop() async throws {
    host.usesPersistentSessions = false
    try await runWithAgents {
      let agent = try await makeAgent()
      #expect(!agent.isKept)
      let first = try #require(agent.record?.holderID)
      agent.send("Hello")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }
      let sessionID = agent.currentSessionID
      try await lose()
      try await wait(for: "the agent to notice") { !agent.isAttached }
      // The agent ends a little later than its connection. That's no crash.
      try await Task.sleep(for: .seconds(4))
      await session.connect(openTerminal: false)
      try await wait(for: "the agent to be back") {
        #expect(agent.items.count == 2, "the conversation stays on the screen meanwhile")
        return agent.isAttached && agent.state.phase == .ready
      }
      #expect(agent.record?.holderID != first)
      #expect(agent.currentSessionID == sessionID)
      #expect(words(of: agent) == ["> Hello", "You said: Hello"])
      #expect(try await !isRunning(first))
    }
  }

  @Test("An agent that crashes says so, and starts again with its session")
  func restarts() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("Hello")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }
      agent.send("crash")
      try await wait(for: "the crash") {
        agent.link == .interrupted(.exited(status: 3, complaint: "acp-agent: no luck"))
      }
      #expect(agent.record?.phase == .idle)
      #expect(session.phase == .connected)
      #expect(agent.draft == "crash", "whether to say that again is up to the user")
      #expect(agent.queue.isEmpty)
      await agent.restart()
      try await wait(for: "the agent to be back") {
        agent.isAttached && agent.state.phase == .ready
      }
      #expect(words(of: agent).prefix(2) == ["> Hello", "You said: Hello"])
    }
  }

  @Test("Stopping an agent leaves nothing of it on the server")
  func stops() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let holderID = try #require(agent.record?.holderID)
      #expect(try await isRunning(holderID))
      await agent.stop()
      #expect(agent.link == .off)
      #expect(!agent.isRunning)
      try await wait(for: "the end of the agent") { host.agents.leftovers.isEmpty }
      #expect(try await !isRunning(holderID))
      #expect(session.usedHolderIDs.isEmpty)
    }
  }

  @Test("What couldn't be stopped is stopped at the next connection")
  func stopsLater() async throws {
    try #require(TestServer.hasTmux)
    try await runWithAgents {
      let agent = try await makeAgent()
      let holderID = try #require(agent.record?.holderID)
      try await lose()
      await agent.stop()
      #expect(host.agents.leftovers.map(\.holderID) == [holderID])
      #expect(try await isRunning(holderID))
      await session.connect(openTerminal: false)
      try await wait(for: "the end of the agent") { host.agents.leftovers.isEmpty }
      #expect(try await !isRunning(holderID))
    }
  }

  @Test("Cancelling a new session stops its agent")
  func dropsDraft() async throws {
    try await runWithAgents {
      _ = try await makeDraft()
      let holderID = try #require(host.agents.leftovers.first?.holderID)
      #expect(try await isRunning(holderID))
      model.dropAgentDraft()
      try await wait(for: "the end of the agent") { host.agents.leftovers.isEmpty }
      #expect(try await !isRunning(holderID))
      #expect(try context.fetch(FetchDescriptor<AgentSessionRecord>()).isEmpty)
    }
  }

  @Test("Cancelling while a new session starts leaves none behind")
  func dropsStartingDraft() async throws {
    try await runWithAgents {
      _ = try await makeDraft()
      let starting = Task { try await model.startAgentSession(in: "~") }
      // Now it waits for the server to look at the folder.
      await Task.yield()
      model.dropAgentDraft()
      try await starting.value
      try await wait(for: "the end of the agent") { host.agents.leftovers.isEmpty }
      #expect(try context.fetch(FetchDescriptor<AgentSessionRecord>()).isEmpty)
      #expect(model.agentPath.isEmpty)
      #expect(session.usedHolderIDs.isEmpty)
    }
  }

  @Test("A saved session goes on, and only once")
  func resumes() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      agent.send("Hello")
      try await wait(for: "the answer") { agent.state.phase == .ready && agent.items.count == 2 }
      let sessionID = try #require(agent.currentSessionID)
      model.remove(try #require(agent.record))
      try await wait(for: "the record to go") {
        (try? context.fetch(FetchDescriptor<AgentSessionRecord>()).isEmpty) == true
      }

      let draft = try await makeDraft()
      let saved = try #require(draft.savedSessions.first { $0.id == sessionID })
      model.resumeAgentSession(saved)
      try await wait(for: "the conversation") { draft.state.phase == .ready }
      #expect(words(of: draft) == ["> Hello", "You said: Hello"])

      _ = try await makeDraft()
      model.resumeAgentSession(saved)
      #expect(model.agentPath == [draft.id])
      #expect(try context.fetch(FetchDescriptor<AgentSessionRecord>()).count == 1)
      try await wait(for: "the end of the other agent") { host.agents.leftovers.isEmpty }
    }
  }

  @Test("A missing login is a problem that can be solved")
  func signsIn() async throws {
    let file = "${ACP_AGENT_HOME:-$HOME}/.acp-agent-signed-out"
    let connection = try await TestServer.connect()
    defer { connection.close() }
    try await runWithAgents {
      let draft = try await makeDraft()
      _ = try await connection.exec("touch \(file)")
      do {
        try await model.startAgentSession(in: "~")
        try await wait(for: "the problem") { draft.state.problem?.kind == .signIn }
      } catch {
        _ = try? await connection.exec("rm \(file)")
        throw error
      }
      _ = try await connection.exec("rm \(file)")
      await draft.restart()
      try await wait(for: "the session") { draft.state.phase == .ready }
      #expect(draft.state.problem == nil)
    }
  }

  @Test("A folder that isn't there is an error, and the draft stays")
  func missesFolder() async throws {
    try await runWithAgents {
      let draft = try await makeDraft()
      await #expect(throws: SSHClientError.self) {
        try await model.startAgentSession(in: "/no/such/folder")
      }
      #expect(model.agentDraft === draft)
      #expect(draft.isDraft)
      #expect(try await draft.browse("/").folders.contains("usr"))
    }
  }

  @Test("The connection stays for an agent after the last tab closes")
  func outlivesTabs() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      try await closeOnlyTab()
      #expect(session.tabs.isEmpty)
      agent.send("Still there?")
      try await wait(for: "the answer") { words(of: agent).last == "You said: Still there?" }

      session.reopenTerminal()
      try await wait(for: "another shell") { session.selectedTab?.isRunning == true }
      #expect(session.reasonWithoutTerminal == nil)
      session.close(try #require(session.selectedTab))
      let holderID = try #require(agent.record?.holderID)
      await agent.stop()
      // The agent ends first, and then the connection.
      try await wait(for: "the end of the connection") { session.phase == .idle }
      #expect(host.agents.leftovers.isEmpty)
      #expect(try await !isRunning(holderID))
    }
  }

  @Test("Only so many agents share a connection, however they start")
  func limitsAgents() async throws {
    try await runWithAgents {
      let limit = AgentSession.maxAttachedCount
      var agents: [AgentSession] = []
      for _ in 0..<limit { agents.append(try await makeAgent()) }
      func countAttached() -> Int { agents.count(where: \.isAttached) }
      #expect(countAttached() == limit)
      // Already the draft needs a channel.
      let draft = try await makeDraft()
      #expect(countAttached() == limit - 1)
      model.dropAgentDraft()
      try await wait(for: "the end of the draft") { draft.link == .off }

      agents.append(try await makeAgent())
      for agent in agents { await agent.letGo() }
      for agent in agents { agent.open() }
      var mostAttached = 0
      try await wait(for: "all to settle") {
        mostAttached = max(mostAttached, countAttached())
        return !agents.contains { $0.link == .connecting }
      }
      let links = agents.map(\.link)
      #expect(mostAttached == limit, "\(links)")
      #expect(countAttached() == limit, "\(links)")
      #expect(links.count { $0 == .off } == 1, "\(links)")
    }
  }

  @Test("An agent that would forget its conversation doesn't make room")
  func keepsForgetfulAgents() async throws {
    host.usesPersistentSessions = false
    let command = try #require(host.enabledAgents.first).command
    for id in host.agents.added.map(\.id) { host.agents.remove(id) }
    host.agents.add(name: "forgetful", command: "ACP_AGENT_FORGETS=true \(command)")
    try await runWithAgents {
      var agents: [AgentSession] = []
      for _ in 0..<AgentSession.maxAttachedCount { agents.append(try await makeAgent()) }
      #expect(!agents.contains { $0.canRest })
      model.draftAgentSession(with: try #require(host.enabledAgents.first), on: host)
      let draft = try #require(model.agentDraft)
      let error = AppModel.TooManyAgents(hostName: session.hostName)
      try await wait(for: "the refusal") {
        draft.link == .interrupted(.failed(error.localizedDescription))
      }
      #expect(agents.allSatisfy { $0.isAttached })
    }
  }

  @Test(
    "Without tabs, an agent comes back when only its channel is lost",
    .enabled(if: TestServer.hasTmux)
  )
  func reattachesWithoutTabs() async throws {
    try await runWithAgents {
      let agent = try await makeAgent()
      let holderID = try #require(agent.record?.holderID)
      try await closeOnlyTab()
      // A channel that is lost right away counts as a problem of the server.
      try await Task.sleep(for: .seconds(5))
      try await cutChannel(to: holderID)
      try await wait(for: "the agent to notice") { !agent.isAttached }
      try await wait(for: "the agent to be back") { agent.isAttached }
      #expect(session.phase == .connected)
      #expect(agent.record?.holderID == holderID)
      agent.send("Hello")
      try await wait(for: "the answer") { words(of: agent).last == "You said: Hello" }
    }
  }

  @Test("Without tabs, an agent that can't start still says why")
  func failsWithoutTabs() async throws {
    let folder = "/tmp/tern-\(UUID().uuidString)"
    let connection = try await TestServer.connect()
    defer { connection.close() }
    _ = try await connection.exec("mkdir \(folder)")
    try await runWithAgents {
      let agent = try await makeDraft()
      try await model.startAgentSession(in: folder)
      try await wait(for: "the new session") { agent.state.phase == .ready }
      try await closeOnlyTab()
      _ = try await connection.exec("rmdir \(folder)")
      await agent.restart()
      try await wait(for: "the problem") {
        agent.link == .interrupted(.failed(SSHClientError.folderMissing.localizedDescription))
      }
    }
  }
}
