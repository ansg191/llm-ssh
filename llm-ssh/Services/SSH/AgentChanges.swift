import Foundation

// What Rust says about a conversation with a coding agent, and what Tern can do in it. The format
// is that of rust/src/agents/changes.rs, and `AgentChanges.json` in the tests has examples of it.

/// Something new in a conversation.
///
/// The rest stays as it was.
nonisolated enum AgentChange: Equatable, Sendable {
  /// The conversation starts over: all items are gone.
  case reset
  /// An item that is new, or replaces the one with the same ID.
  case item(AgentItem)
  /// All that the agent waits for.
  case permissions([AgentPermission])
  /// All that can be chosen.
  case options([AgentOption])
  /// All commands that a message can start with.
  case commands([AgentCommand])
  /// How many tokens the model has in view, and how many it can have.
  case usage(AgentUsage)
  /// More of the agent's saved sessions.
  ///
  /// The first of them replace those from before.
  case sessions([SavedAgentSession], isFirst: Bool, isLast: Bool)
  /// The agent has these prompts, by their IDs.
  ///
  /// Until it says so, one may be lost.
  case received([String])
  case state(AgentState)
  /// All that happened before Tern attached has been said by now.
  ///
  /// The agent wrote something that many seconds ago, if the server can tell.
  case caughtUp(quietSeconds: Int?)
  /// Nothing comes after this.
  case closed(AgentClosing)
}

/// A part of a conversation.
///
/// They are shown in the order of their IDs.
nonisolated struct AgentItem: Equatable, Identifiable, Sendable {
  enum Content: Equatable, Sendable {
    case user(String)
    /// What the agent says, in Markdown.
    case agent(String)
    case thought(String)
    case plan([AgentPlanEntry])
    case tool(AgentTool)
    /// The agent stopped before it was done.
    case stopped(StopReason)
    /// The agent couldn't do what it was asked for, and says why.
    case failed(String)
  }

  enum StopReason: String, Decodable, Sendable {
    case cancelled, maxTokens, maxRequests, refusal, other
  }

  var id: Int
  var content: Content
}

nonisolated struct AgentPlanEntry: Decodable, Equatable, Sendable {
  var text: String
  var status: AgentStatus
}

/// How far something has come.
nonisolated enum AgentStatus: String, Decodable, Sendable {
  case pending
  case running
  case done
  case failed
  /// The turn ended before this did.
  case stopped
}

/// Something that the agent does, with a command or a file, say.
nonisolated struct AgentTool: Decodable, Equatable, Sendable {
  enum Kind: String, Decodable, Sendable {
    case read, edit, delete, move, search, execute, think, fetch, switchMode, other
  }

  var kind: Kind
  var status: AgentStatus
  /// What the agent calls it.
  var title: String
  /// The whole command, if it runs one.
  var command: String?
  /// Where the command runs, if that isn't the session's folder.
  var folder: String?
  /// The file it's about, relative to the session's folder if it's in there.
  var path: String?
  var output: String
  /// How many lines came out of it in all.
  ///
  /// `output` may have less.
  var lineCount: Int
  var diffs: [AgentDiff]

  private enum CodingKeys: String, CodingKey {
    case kind = "tool"
    case status
    case title
    case command
    case folder
    case path
    case output
    case lineCount
    case diffs
  }
}

/// A change to a file.
nonisolated struct AgentDiff: Decodable, Equatable, Sendable {
  struct Line: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case same, added, removed }

    var kind: Kind
    /// Its number in the new file, or in the old one if it's gone.
    var number: Int
    var text: String
    /// Whether this is the rest of a long line that starts above.
    var isContinued = false
  }

  var path: String
  /// Whether there was no such file before.
  var isNew: Bool
  /// How many lines were added.
  var added: Int
  /// How many lines were removed.
  var removed: Int
  /// The changes with a few lines around them.
  var hunks: [[Line]]
  /// Whether there are more lines than these.
  var isCut: Bool
}

/// Something that the agent only does if the user lets it.
nonisolated struct AgentPermission: Decodable, Equatable, Identifiable, Sendable {
  struct Option: Decodable, Equatable, Identifiable, Sendable {
    enum Kind: String, Decodable, Sendable {
      case allowOnce
      case allowAlways
      case rejectOnce
      case rejectAlways
      /// One that this version of Tern doesn't know.
      case other
    }

    var id: String
    var name: String
    var kind: Kind
  }

  var id: String
  var tool: AgentTool
  /// All that the agent passes to the tool, as JSON.
  var input: String?
  /// The answers that the agent takes, in its order.
  var options: [Option]
}

/// Something about a session that the user can choose.
nonisolated struct AgentOption: Decodable, Equatable, Identifiable, Sendable {
  enum Category: String, Decodable, Sendable { case mode, model, effort, other }

  struct Choice: Decodable, Equatable, Sendable {
    var value: String
    var name: String
    var description: String?
    /// The name of the group it's in, if there are groups.
    var group: String?
  }

  var id: String
  var name: String
  var description: String?
  var category: Category
  /// One of the choices, or `true` or `false` for something to turn on and off.
  var value: String
  var choices: [Choice]
  var isToggle: Bool

  /// What to call the value.
  var valueName: String {
    choices.first { $0.value == value }?.name ?? value
  }
}

/// A command that a message can start with, after a `/`.
nonisolated struct AgentCommand: Decodable, Equatable, Sendable {
  var name: String
  var description: String
  /// What to write after it.
  var hint: String?
}

/// How full the model's context is.
nonisolated struct AgentUsage: Decodable, Equatable, Sendable {
  /// How many tokens the model has in view.
  var used: Int
  /// How many it can have.
  var size: Int
}

/// A session that an agent has saved on the server.
nonisolated struct SavedAgentSession: Decodable, Equatable, Identifiable, Sendable {
  var id: String
  var folder: String
  var title: String?
  /// When something last happened in it, as ISO 8601.
  var updatedAt: String?

  var date: Date? {
    guard let updatedAt else { return nil }
    return (try? Date(updatedAt, strategy: .iso8601))
      ?? (try? Date(updatedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
  }
}

/// Where a conversation stands.
nonisolated struct AgentState: Decodable, Equatable, Sendable {
  enum Phase: String, Codable, Sendable {
    /// The agent hasn't said anything yet.
    case starting
    /// It waits for a session to be made or loaded.
    case idle
    /// It makes or loads one.
    case opening
    /// It waits for a message.
    case ready
    case working
    /// It waits for a permission.
    case needsYou

    /// Whether it's in the middle of a turn.
    var isBusy: Bool { self == .working || self == .needsYou }
  }

  struct Problem: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable {
      /// The user has to sign in first.
      case signIn
      /// The session is open somewhere else.
      case busy
      /// It speaks another version of ACP.
      case unsupported
      case failed
    }

    var kind: Kind
    /// What the agent says about it.
    var message: String
  }

  /// A way to sign in, in a terminal.
  struct SignIn: Decodable, Equatable, Sendable {
    var name: String
    var description: String?
    /// What to add to the agent's command line for it.
    ///
    /// Empty if the agent doesn't say.
    var arguments: [String]
  }

  var phase = Phase.starting
  /// What went wrong with the session, until the next attempt.
  var problem: Problem?
  var sessionID: String?
  var title: String?
  var folder: String?
  /// What the agent calls itself.
  var agentName: String?
  var agentVersion: String?
  /// Whether it can go on with a session that it has saved.
  var canLoad = false
  /// Whether it can list them.
  var canList = false
  var signIn: [SignIn] = []

  private enum CodingKeys: String, CodingKey {
    case phase
    case problem
    case sessionID = "sessionId"
    case title
    case folder
    case agentName
    case agentVersion
    case canLoad
    case canList
    case signIn
  }
}

/// Why there is nothing more to read from an agent.
nonisolated enum AgentClosing: Equatable, Sendable {
  /// The agent has ended.
  ///
  /// The last line that it wrote to stderr may say why.
  case exited(status: Int?, complaint: String)
  /// There is no such agent on the server any more.
  case gone
  /// Somebody else attached to the agent, with Tern on another device, say.
  ///
  /// Before this was known, the agent may already have answered messages that only the other one
  /// knows. So another attachment has to read all from the start.
  case taken
  /// The channel or the whole connection was closed.
  ///
  /// The agent may still be there.
  case detached
}

/// Something that the user does in a conversation.
nonisolated enum AgentAction: Equatable, Sendable {
  case newSession(folder: String)
  /// Goes on with a session that the agent has saved.
  case loadSession(id: String, folder: String)
  case listSessions
  /// Asks the agent for something.
  ///
  /// The ID is Tern's own. A prompt that the agent has already isn't sent again.
  case prompt(id: String, text: String)
  /// Stops what the agent is doing, and turns down all that it waits for.
  case cancel
  case answer(permission: String, option: String)
  case setOption(id: String, value: String)
}

/// A program that was found on a server.
nonisolated struct FoundProgram: Codable, Equatable, Sendable {
  var name: String
  var path: String
}

/// A folder on a server, and the names of those in it.
nonisolated struct RemoteFolder: Decodable, Equatable, Sendable {
  var path: String
  var folders: [String]
}

/// An agent on a server that some Tern started.
nonisolated struct HeldAgent: Decodable, Equatable, Identifiable, Sendable {
  var id: String
  var isRunning: Bool
  var name: String
  var folder: String
}

// MARK: - JSON

nonisolated extension AgentChange: Decodable {
  private enum CodingKeys: String, CodingKey {
    case type, permissions, options, commands, sessions, isFirst, isLast, prompts, quietSeconds
  }

  private enum Kind: String, Decodable {
    case reset, item, permissions, options, commands, usage, sessions, received, state, caughtUp
    case closed
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Kind.self, forKey: .type) {
    case .reset: self = .reset
    case .item: self = .item(try AgentItem(from: decoder))
    case .permissions: self = .permissions(try container.decode(forKey: .permissions))
    case .options: self = .options(try container.decode(forKey: .options))
    case .commands: self = .commands(try container.decode(forKey: .commands))
    case .usage: self = .usage(try AgentUsage(from: decoder))
    case .sessions:
      self = .sessions(
        try container.decode(forKey: .sessions),
        isFirst: try container.decode(forKey: .isFirst),
        isLast: try container.decode(forKey: .isLast)
      )
    case .received: self = .received(try container.decode(forKey: .prompts))
    case .state: self = .state(try AgentState(from: decoder))
    case .caughtUp:
      self = .caughtUp(quietSeconds: try container.decodeIfPresent(Int.self, forKey: .quietSeconds))
    case .closed: self = .closed(try AgentClosing(from: decoder))
    }
  }
}

nonisolated extension AgentItem: Decodable {
  private enum CodingKeys: String, CodingKey { case id, kind, text, entries, reason, message }

  private enum Kind: String, Decodable { case user, agent, thought, plan, tool, stopped, failed }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let content: Content =
      switch try container.decode(Kind.self, forKey: .kind) {
      case .user: .user(try container.decode(forKey: .text))
      case .agent: .agent(try container.decode(forKey: .text))
      case .thought: .thought(try container.decode(forKey: .text))
      case .plan: .plan(try container.decode(forKey: .entries))
      case .tool: .tool(try AgentTool(from: decoder))
      case .stopped: .stopped(try container.decode(forKey: .reason))
      case .failed: .failed(try container.decode(forKey: .message))
      }
    self.init(id: try container.decode(forKey: .id), content: content)
  }
}

nonisolated extension AgentClosing: Decodable {
  private enum CodingKeys: String, CodingKey { case reason, status, complaint }

  private enum Reason: String, Decodable { case exited, gone, taken, detached }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Reason.self, forKey: .reason) {
    case .exited:
      self = .exited(
        status: try container.decodeIfPresent(Int.self, forKey: .status),
        complaint: try container.decode(forKey: .complaint)
      )
    case .gone: self = .gone
    case .taken: self = .taken
    case .detached: self = .detached
    }
  }
}

nonisolated extension AgentAction: Encodable {
  private enum CodingKeys: String, CodingKey {
    case type, folder, id, text, permission, option, value
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .newSession(let folder):
      try container.encode("newSession", forKey: .type)
      try container.encode(folder, forKey: .folder)
    case .loadSession(let id, let folder):
      try container.encode("loadSession", forKey: .type)
      try container.encode(id, forKey: .id)
      try container.encode(folder, forKey: .folder)
    case .listSessions:
      try container.encode("listSessions", forKey: .type)
    case .prompt(let id, let text):
      try container.encode("prompt", forKey: .type)
      try container.encode(id, forKey: .id)
      try container.encode(text, forKey: .text)
    case .cancel:
      try container.encode("cancel", forKey: .type)
    case .answer(let permission, let option):
      try container.encode("answer", forKey: .type)
      try container.encode(permission, forKey: .permission)
      try container.encode(option, forKey: .option)
    case .setOption(let id, let value):
      try container.encode("setOption", forKey: .type)
      try container.encode(id, forKey: .id)
      try container.encode(value, forKey: .value)
    }
  }
}

nonisolated extension KeyedDecodingContainer {
  /// Decodes a value whose type is clear from where it goes.
  ///
  /// - Parameter key: The key that the value is stored at.
  /// - Returns: The value.
  /// - Throws: A `DecodingError` if there's no such value.
  fileprivate func decode<Value: Decodable>(forKey key: Key) throws -> Value {
    try decode(Value.self, forKey: key)
  }
}
