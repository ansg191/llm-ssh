import Foundation
import Testing

@testable import llm_ssh

/// What Rust and Swift tell each other about agents.
///
/// A test in rust/src/agents/conversation.rs writes AgentChanges.json, and says how it comes about.
@Suite("Changes from agents")
struct AgentChangeTests {
  private final class Here {}

  private struct Examples: Decodable {
    var changes: [AgentChange]
    var programs: [FoundProgram]
    var folder: RemoteFolder
    var agents: [HeldAgent]
  }

  private let data: Data

  init() throws {
    let url = try #require(
      Bundle(for: Here.self).url(forResource: "AgentChanges", withExtension: "json")
    )
    data = try Data(contentsOf: url)
  }

  @Test("Everything that Rust says about a conversation is understood")
  func decodesChanges() throws {
    let changes = try JSONDecoder().decode(Examples.self, from: data).changes
    #expect(changes.contains(.reset))
    #expect(changes.contains(.caughtUp(quietSeconds: 7)))
    #expect(changes.contains(.item(AgentItem(id: 0, content: .user("Fix the tests")))))
    #expect(changes.contains(.item(AgentItem(id: 5, content: .stopped(.refusal)))))
    #expect(changes.contains(.item(AgentItem(id: 7, content: .failed("Overloaded")))))
    #expect(changes.contains(.received(["p1"])))
    #expect(changes.contains(.usage(AgentUsage(used: 38, size: 200))))
    #expect(
      changes.suffix(4) == [
        .closed(.exited(status: 1, complaint: "no luck")),
        .closed(.gone),
        .closed(.taken),
        .closed(.detached),
      ]
    )

    let permission = try #require(
      changes.compactMap { if case .permissions(let all) = $0 { all.first } else { nil } }.first
    )
    #expect(permission.tool.command == "cargo test")
    #expect(permission.options.map(\.kind).prefix(2) == [.allowOnce, .other])
    #expect(permission.input?.contains("cwd") == true)

    let tools = changes.compactMap { change -> AgentTool? in
      if case .item(let item) = change, case .tool(let tool) = item.content { tool } else { nil }
    }
    let diff = try #require(tools.last?.diffs.first)
    #expect(
      diff.hunks == [
        [
          AgentDiff.Line(kind: .removed, number: 1, text: "1"),
          AgentDiff.Line(kind: .added, number: 1, text: "2"),
        ]
      ]
    )

    let options = changes.compactMap { if case .options(let all) = $0 { all } else { nil } }
    #expect(options.first?.map(\.valueName) == ["X", "true"])

    let problems = changes.compactMap { change -> AgentState.Problem? in
      if case .state(let state) = change { state.problem } else { nil }
    }
    #expect(problems.map(\.kind) == [.signIn])
  }

  @Test("Everything that Rust says about a server is understood")
  func decodesTheRest() throws {
    let examples = try JSONDecoder().decode(Examples.self, from: data)
    #expect(examples.programs == [FoundProgram(name: "fx", path: "/bin/fx")])
    #expect(examples.folder == RemoteFolder(path: "/a", folders: ["b"]))
    #expect(examples.agents == [HeldAgent(id: "one", isRunning: true, name: "fx", folder: "/a")])
  }

  @Test("Rust understands everything that the user can do")
  func encodesActions() throws {
    let actions: [AgentAction] = [
      .newSession(folder: "/a"),
      .loadSession(id: "s0", folder: "/a"),
      .listSessions,
      .prompt(id: "p3", text: "Hi"),
      .cancel,
      .answer(permission: "answer-30", option: "once"),
      .setOption(id: "model", value: "x"),
    ]
    let examples = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(actions))
    #expect(encoded as? NSArray == examples["actions"] as? NSArray)
  }

  @Test("Dates come with and without fractions of a second")
  func readsDates() {
    let plain = SavedAgentSession(id: "a", folder: "/", updatedAt: "2026-12-30T12:13:02Z")
    let exact = SavedAgentSession(id: "a", folder: "/", updatedAt: "2026-12-30T12:13:02.500Z")
    #expect(plain.date == Date(timeIntervalSince1970: 1_798_632_782))
    #expect(exact.date == plain.date?.addingTimeInterval(0.5))
    #expect(SavedAgentSession(id: "a", folder: "/", updatedAt: "yesterday").date == nil)
  }
}

@Suite("Agents of a host")
struct HostAgentsTests {
  private func agents(_ programs: [String: String]) -> HostAgents {
    var agents = HostAgents()
    agents.programs = programs.map { FoundProgram(name: $0.key, path: $0.value) }
    return agents
  }

  @Test("Found agents start with their full path")
  func startsFoundAgents() {
    let found = agents(["fx": "/home/a/.local/bin/fx", "opencode": "/opt/my tools/opencode"])
    #expect(found.all.map(\.name) == ["opencode", "fx"])
    #expect(
      found.all.map(\.command) == ["'/opt/my tools/opencode' acp", "/home/a/.local/bin/fx acp"]
    )
    #expect(found.all.map(\.loginCommand) == ["opencode auth login", "fx login"])
  }

  @Test("Claude Code needs its adapter")
  func needsAdapter() {
    let without = agents(["claude": "/bin/claude"])
    #expect(without.found.map(\.name) == ["Claude Code"])
    #expect(without.found.map(\.path) == ["/bin/claude"])
    #expect(without.all.isEmpty)
    let with = agents(["claude": "/bin/claude", "claude-agent-acp": "/bin/claude-agent-acp"])
    #expect(with.all.map(\.command) == ["/bin/claude-agent-acp"])
  }

  @Test("On production hosts, agents are off until the user turns them on")
  func isOffInProduction() {
    var agents = agents(["fx": "/bin/fx", "opencode": "/bin/opencode"])
    #expect(agents.enabled(isProd: false).map(\.id) == ["opencode", "fx"])
    #expect(agents.enabled(isProd: true).isEmpty)
    agents.turn("fx", on: true)
    agents.turn("opencode", on: false)
    #expect(agents.enabled(isProd: true).map(\.id) == ["fx"])
    #expect(agents.enabled(isProd: false).map(\.id) == ["fx"])
    agents.add(name: "goose", command: "goose acp")
    #expect(agents.enabled(isProd: true).map(\.name) == ["fx", "goose"])
    agents.remove(agents.added[0].id)
    #expect(agents.enabled(isProd: true).map(\.name) == ["fx"])
  }

  @Test("Remembers what to stop, and where sessions were started")
  func remembers() {
    var agents = HostAgents()
    agents.addLeftover("one", at: "a@b")
    agents.addLeftover("one", at: "a@b")
    agents.addLeftover("two", at: "a@c")
    #expect(agents.leftovers.map(\.holderID) == ["one", "two"])
    agents.forgetLeftovers(["one"])
    #expect(agents.leftovers.map(\.address) == ["a@c"])
    for folder in ["/a", "/b", "/a"] { agents.use(folder: folder) }
    #expect(agents.folders == ["/a", "/b"])
  }

  @Test("The host's settings say how many agents are on")
  func sumsUp() {
    var agents = HostAgents()
    #expect(agents.summary(isProd: false) == "Not checked yet")
    agents.programs = []
    #expect(agents.summary(isProd: false) == "None found")
    agents.programs = [FoundProgram(name: "fx", path: "/bin/fx")]
    #expect(agents.summary(isProd: false) == "1 on")
    #expect(agents.summary(isProd: true) == "Off")
  }

  @Test("A host keeps its agents")
  func isStored() throws {
    let host = HostRecord(name: "box")
    #expect(host.agents == HostAgents())
    host.agents = agents(["fx": "/bin/fx"])
    #expect(host.enabledAgents.map(\.id) == ["fx"])
    host.isProd = true
    #expect(host.enabledAgents.isEmpty)
  }
}

@Suite("What the app says about agents")
struct AgentTextTests {
  private func tool(_ status: AgentStatus, command: String? = nil) -> AgentTool {
    AgentTool(
      kind: .execute,
      status: status,
      title: "Run the tests",
      command: command,
      output: "",
      lineCount: 0,
      diffs: []
    )
  }

  @Test("The line in the list says what goes on right now")
  func previews() {
    func preview(_ contents: [AgentItem.Content], _ phase: AgentState.Phase) -> String {
      let items = contents.enumerated().map { AgentItem(id: $0.offset, content: $0.element) }
      return AgentText.preview(items: items, permissions: [], phase: phase)
    }
    let plan = AgentItem.Content.plan([
      AgentPlanEntry(text: "Look", status: .done),
      AgentPlanEntry(text: "Fix it", status: .running),
    ])
    #expect(preview([.user("Hi"), plan], .working) == "Fix it")
    #expect(preview([plan, .user("Hi")], .working) == "Working")
    #expect(
      preview([.user("Hi"), .tool(tool(.running, command: "make\n test"))], .working) == "make test"
    )
    #expect(preview([.user("Hi"), plan], .ready) == "")

    let permission = AgentPermission(id: "1", tool: tool(.pending, command: "sudo ls"), options: [])
    #expect(
      AgentText.preview(items: [], permissions: [permission], phase: .needsYou)
        == "Wants to run sudo ls"
    )
  }

  @Test("After a drop it says whether the agent goes on")
  func explainsDrops() {
    func lost(isKept: Bool, wasBusy: Bool) -> String {
      AgentText.lost("Lost it", agent: "fx", host: "box", isKept: isKept, wasBusy: wasBusy)
    }
    #expect(lost(isKept: true, wasBusy: true) == "Lost it. fx keeps working on box.")
    #expect(lost(isKept: true, wasBusy: false) == "Lost it. fx keeps running on box.")
    #expect(
      lost(isKept: false, wasBusy: true)
        == "Lost it. fx stopped with it. Reconnect to continue its session."
    )
    #expect(
      AgentText.exited(status: 1, complaint: "", isSaved: true)
        == "It exited with status 1. Your conversation is saved on the server."
    )
    #expect(
      AgentText.exited(status: nil, complaint: "no\n luck", isSaved: false)
        == "It was ended on the server. Its last words: “no luck”."
    )
  }

  @Test("Characters that can't be seen get a mark")
  func marksHiddenCharacters() {
    #expect(AgentText.visible("ls -la\n\tpwd é 日本") == "ls -la\n\tpwd é 日本")
    #expect(AgentText.visible("a\u{202E}b\u{200B}c") == "a⟨U+202E⟩b⟨U+200B⟩c")
    #expect(AgentText.visible("a\u{A0}b\u{1B}c\r") == "a⟨U+A0⟩b⟨U+1B⟩c⟨U+D⟩")
  }

  @Test("Paths in the user's home are short")
  func shortensFolders() {
    #expect(AgentText.folder("/home/ops/src", user: "ops") == "~/src")
    #expect(AgentText.folder("/Users/ops", user: "ops") == "~")
    #expect(AgentText.folder("/root/a", user: "root") == "~/a")
    #expect(AgentText.folder("/home/opsy", user: "ops") == "/home/opsy")
    #expect(AgentText.folder("/ops/a", user: "ops") == "/ops/a")
  }

  @Test("A long conversation starts further down, in steps")
  func firstShownSegment() {
    let firsts = [0, 60, 89, 90, 119, 120, 1000].map(AgentSegment.firstShown(of:))
    #expect(firsts == [0, 0, 0, 30, 30, 60, 930])
  }

  @Test("What an agent does in a row is one card, and finished changes have their own")
  func groupsTools() {
    let diff = AgentDiff(path: "a", isNew: false, added: 0, removed: 0, hunks: [], isCut: false)
    var change = tool(.done)
    change.diffs = [diff]
    var openChange = change
    openChange.status = .running
    let contents: [AgentItem.Content] = [
      .user("Hi"),
      .tool(tool(.done)),
      .tool(tool(.failed)),
      .tool(change),
      .tool(openChange),
      .agent("Done"),
    ]
    let items = contents.enumerated().map { AgentItem(id: $0.offset, content: $0.element) }
    let segments = AgentSegment.all(of: items)
    #expect(segments.map(\.id) == [0, 1, 3, 4, 5])
    guard case .tools(let steps) = segments[1] else {
      Issue.record("\(segments[1]) isn't a group")
      return
    }
    #expect(steps.map(\.id) == [1, 2])
    #expect(segments[2] == .changes(id: 3, change))
  }

  @Test("Saved sessions are grouped by week")
  func groupsSavedSessions() throws {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = .gmt
    // A Wednesday.
    let now = try Date("2026-12-30T12:00:00Z", strategy: .iso8601)
    func session(_ id: String, _ date: String?) -> SavedAgentSession {
      SavedAgentSession(id: id, folder: "/", title: nil, updatedAt: date)
    }
    let groups = ResumeAgentView.groups(
      of: [
        session("undated", nil),
        session("sunday", "2026-12-27T23:00:00Z"),
        session("monday", "2026-12-28T01:00:00Z"),
        session("today", "2026-12-30T11:00:00Z"),
        session("old", "2026-12-20T23:00:00Z"),
      ],
      now: now,
      calendar: calendar
    )
    #expect(groups.map(\.title) == ["This week", "Last week", "Earlier"])
    #expect(
      groups.map { $0.sessions.map(\.id) } == [
        ["today", "monday"],
        ["sunday"],
        ["old", "undated"],
      ]
    )
    let yesterday = now.addingTimeInterval(-86_400)
    #expect(ResumeAgentView.day(of: yesterday, now: now, calendar: calendar) == "Yesterday")
  }
}
