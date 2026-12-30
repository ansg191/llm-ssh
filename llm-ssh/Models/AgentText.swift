import Foundation

/// What the app says about coding agents.
enum AgentText {
  /// What a session is about right now.
  ///
  /// - Parameters:
  ///   - items: The conversation.
  ///   - permissions: What the agent waits for.
  ///   - phase: Where the conversation stands.
  /// - Returns: A line, or nothing if there's nothing going on.
  static func preview(
    items: [AgentItem],
    permissions: [AgentPermission],
    phase: AgentState.Phase
  ) -> String {
    if let permission = permissions.first {
      let tool = permission.tool
      if let command = tool.command { return "Wants to run \(oneLine(command))" }
      return "Wants your OK: \(oneLine(tool.title))"
    }
    guard phase.isBusy else { return "" }
    for item in items.reversed() {
      switch item.content {
      case .user: return "Working"
      case .plan(let entries):
        if let entry = entries.first(where: { $0.status == .running }) {
          return oneLine(entry.text)
        }
      case .tool(let tool) where tool.status == .running:
        return oneLine(tool.command ?? tool.title)
      default: break
      }
    }
    return "Working"
  }

  /// Says that Tern isn't connected to the agent, and what became of it.
  ///
  /// - Parameters:
  ///   - reason: Why the connection is gone.
  ///   - agent: The agent's name.
  ///   - host: The host's name.
  ///   - isKept: Whether the agent goes on without a connection.
  ///   - wasBusy: Whether it was working.
  /// - Returns: The sentences.
  static func lost(
    _ reason: String,
    agent: String,
    host: String,
    isKept: Bool,
    wasBusy: Bool
  ) -> String {
    let end = reason.last?.isPunctuation == true ? "" : "."
    if isKept {
      return "\(reason)\(end) \(agent) keeps \(wasBusy ? "working" : "running") on \(host)."
    }
    return "\(reason)\(end) \(agent) stopped with it. Reconnect to continue its session."
  }

  /// Says how an agent ended.
  ///
  /// - Parameters:
  ///   - status: Its exit status, if there is one.
  ///   - complaint: The last that it wrote to stderr.
  ///   - isSaved: Whether its session can go on.
  /// - Returns: The sentences.
  static func exited(status: Int?, complaint: String, isSaved: Bool) -> String {
    let how = status.map { "It exited with status \($0)." } ?? "It was ended on the server."
    let last = oneLine(complaint)
    let saved = isSaved ? "Your conversation is saved on the server." : nil
    return [how, last.isEmpty ? nil : "Its last words: “\(last)”.", saved].compactMap(\.self)
      .joined(separator: " ")
  }

  /// Says how long ago something was, in very few words.
  ///
  /// - Parameters:
  ///   - date: When it was.
  ///   - now: The time to compare with.
  /// - Returns: Such as "now", "5 min" or "Dec 24".
  static func age(of date: Date, at now: Date) -> String {
    let minutes = Int(now.timeIntervalSince(date) / 60)
    return switch minutes {
    case ..<1: "now"
    case ..<60: "\(minutes) min"
    case ..<(24 * 60): "\(minutes / 60) hr. ago"
    default: date.formatted(.dateTime.month(.abbreviated).day())
    }
  }

  /// Shortens a path with `~` for the user's home, as far as that can be told from the path.
  ///
  /// - Parameters:
  ///   - path: The full path.
  ///   - user: The user's name on the server.
  /// - Returns: The path to show.
  static func folder(_ path: String, user: String) -> String {
    for home in ["/home/\(user)", "/Users/\(user)", "/\(user)"] {
      if home == "/\(user)", user != "root" { continue }
      if path == home { return "~" }
      if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    }
    return path
  }

  /// A text with a mark in place of every character that can't be seen.
  ///
  /// Such characters can make a command look like another one.
  static func visible(_ text: String) -> String {
    var result = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      let isHidden =
        switch scalar.properties.generalCategory {
        case .control: scalar != "\n" && scalar != "\t"
        case .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate:
          true
        case .spaceSeparator: scalar != " "
        // Some letters are blank too.
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}"
        }
      if isHidden {
        result.append(
          contentsOf: "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩".unicodeScalars
        )
      } else {
        result.append(scalar)
      }
    }
    return String(result)
  }

  /// A duration such as "6 s" or "2 min 5 s".
  static func duration(_ duration: Duration) -> String {
    CommandCard.formatLimit(max(1, Int(duration.components.seconds)))
  }

  /// A text without line breaks, for a line in a list.
  static func oneLine(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
