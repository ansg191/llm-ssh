import Foundation

/// A coding agent that speaks the Agent Client Protocol (ACP), and how to start it on a host.
nonisolated struct CodingAgent: Equatable, Identifiable, Sendable {
  /// The same on every host for agents that Tern knows, and random for those that the user added.
  var id: String
  var name: String
  /// The command line that starts it as an ACP server.
  var command: String
  /// What signs in to it in a terminal, if that's known.
  var loginCommand: String?
}

/// An agent that Tern looks for on servers.
nonisolated struct KnownAgent: Sendable {
  var id: String
  var name: String
  /// The program that speaks ACP.
  var program: String
  /// What to pass to the program to make it do that.
  var arguments: [String]
  var loginCommand: String?
  /// The agent's own program, if ACP takes another one next to it.
  var ownProgram: String?

  static let all = [
    KnownAgent(
      id: "opencode",
      name: "opencode",
      program: "opencode",
      arguments: ["acp"],
      loginCommand: "opencode auth login"
    ),
    KnownAgent(id: "fx", name: "fx", program: "fx", arguments: ["acp"], loginCommand: "fx login"),
    KnownAgent(
      id: "claude",
      name: "Claude Code",
      program: "claude-agent-acp",
      arguments: [],
      loginCommand: "claude auth login",
      ownProgram: "claude"
    ),
  ]

  /// The names of all programs to look for.
  static let programs = all.flatMap { [$0.program] + ($0.ownProgram.map { [$0] } ?? []) }
}

/// The coding agents of a host, as this device knows them.
nonisolated struct HostAgents: Codable, Equatable {
  /// An agent that the user added by its command.
  struct Added: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var command: String
  }

  /// An agent that was started and that nobody needs any more.
  struct Leftover: Codable, Equatable {
    /// What it was started as.
    var holderID: String
    /// The address of the server that it runs on.
    var address: String
  }

  /// An agent that was found on the server.
  struct Found: Equatable, Identifiable {
    var id: String
    var name: String
    var path: String
    /// How to start it, or nil if its ACP adapter is missing.
    var agent: CodingAgent?
  }

  /// The programs of agents that are on the server, or nil if nobody looked yet.
  var programs: [FoundProgram]?
  private(set) var added: [Added] = []
  /// What to stop at the next connection.
  private(set) var leftovers: [Leftover] = []
  /// Where sessions were started, the last one first.
  private(set) var folders: [String] = []
  /// What the user turned on or off, by the agent's ID.
  private var switches: [String: Bool] = [:]

  // MARK: Agents

  /// The agents that Tern knows and that are on the server.
  var found: [Found] {
    let pairs = (programs ?? []).map { ($0.name, $0.path) }
    let paths = Dictionary(pairs) { first, _ in first }
    return KnownAgent.all.compactMap { known in
      if let path = paths[known.program] {
        let command = ([Self.quotedIfNeeded(path)] + known.arguments).joined(separator: " ")
        let agent = CodingAgent(
          id: known.id,
          name: known.name,
          command: command,
          loginCommand: known.loginCommand
        )
        return Found(id: known.id, name: known.name, path: path, agent: agent)
      }
      guard let path = known.ownProgram.flatMap({ paths[$0] }) else { return nil }
      return Found(id: known.id, name: known.name, path: path)
    }
  }

  /// All agents that could be used, whether they are on or not.
  var all: [CodingAgent] {
    found.compactMap(\.agent)
      + added.map { CodingAgent(id: $0.id, name: $0.name, command: $0.command) }
  }

  /// The agents that are on.
  ///
  /// - Parameter isProd: Whether it's a production host. There the user has to turn them on.
  /// - Returns: The agents, in the order to show them.
  func enabled(isProd: Bool) -> [CodingAgent] {
    all.filter { isOn($0.id, isProd: isProd) }
  }

  /// Whether the user can start sessions with an agent.
  ///
  /// - Parameters:
  ///   - id: The agent's ID.
  ///   - isProd: Whether it's a production host.
  /// - Returns: What the user said, or else that it's on unless it's a production host.
  func isOn(_ id: String, isProd: Bool) -> Bool { switches[id] ?? !isProd }

  /// Turns an agent on or off, also on production hosts.
  mutating func turn(_ id: String, on isOn: Bool) { switches[id] = isOn }

  /// Adds an agent, which is on from the start: that's what the user adds it for.
  mutating func add(name: String, command: String) {
    let agent = Added(id: UUID().uuidString, name: name, command: command)
    added.append(agent)
    switches[agent.id] = true
  }

  mutating func remove(_ id: String) {
    added.removeAll { $0.id == id }
    switches[id] = nil
  }

  /// Quotes a path for the shell, but only one that needs it, since people read it.
  private static func quotedIfNeeded(_ path: String) -> String {
    let plainSymbols = "/._-+".unicodeScalars
    let isPlain = path.unicodeScalars.allSatisfy {
      $0.properties.isAlphabetic || $0.properties.numericType != nil || plainSymbols.contains($0)
    }
    return isPlain ? path : ShellSession.shellQuote(path)
  }

  // MARK: Leftovers

  /// Notes that an agent has to be stopped at the next connection to an address.
  mutating func addLeftover(_ holderID: String, at address: String) {
    guard !leftovers.contains(where: { $0.holderID == holderID }) else { return }
    leftovers.append(Leftover(holderID: holderID, address: address))
  }

  /// Notes that agents are stopped, or in use after all.
  mutating func forgetLeftovers(_ holderIDs: [String]) {
    leftovers.removeAll { holderIDs.contains($0.holderID) }
  }

  // MARK: Folders

  /// Puts a folder at the front of those that were used.
  mutating func use(folder: String) {
    folders.removeAll { $0 == folder }
    folders.insert(folder, at: 0)
    folders = Array(folders.prefix(8))
  }
}

extension HostAgents {
  /// What the row that leads to a host's agents says, such as "3 on".
  ///
  /// - Parameter isProd: Whether it's a production host.
  /// - Returns: A few words.
  func summary(isProd: Bool) -> String {
    if found.isEmpty, added.isEmpty { return programs == nil ? "Not checked yet" : "None found" }
    let count = enabled(isProd: isProd).count
    return count == 0 ? "Off" : "\(count) on"
  }
}

extension HostRecord {
  /// The host's coding agents, as this device knows them.
  ///
  /// Every access decodes JSON, so read it once if you need it more than once.
  var agents: HostAgents {
    get { (try? JSONDecoder().decode(HostAgents.self, from: agentsData)) ?? HostAgents() }
    set {
      guard newValue != agents, let data = try? JSONEncoder().encode(newValue) else { return }
      agentsData = data
    }
  }

  /// The agents that the user can start sessions with.
  var enabledAgents: [CodingAgent] { agents.enabled(isProd: effectiveIsProd) }
}
