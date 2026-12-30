import Foundation
import Observation
import SwiftData

/// A conversation with a coding agent on a host.
///
/// The agent runs on the server and goes on without Tern if the host has tmux. This attaches to it,
/// shows what it says and passes on what the user wants. Rust speaks the protocol and knows the
/// conversation; this decides when to connect, start and stop.
///
/// A new session begins as a draft: the agent already runs and says what sessions it has saved, but
/// there is no record yet.
@Observable
final class AgentSession: Identifiable {
  /// Whether Tern can talk to the agent.
  enum Link: Equatable {
    /// Nobody asked for it yet, or Tern let go of the agent.
    case off
    case connecting
    case attached
    case interrupted(Interruption)
  }

  enum Interruption: Equatable {
    /// The connection went away, with the reason for the user.
    case lost(String)
    /// Tern couldn't connect to the host.
    case notConnected(String)
    /// Tern couldn't start the agent or attach to it.
    case failed(String)
    /// The agent ended by itself. The complaint is the last that it wrote to stderr.
    case exited(status: Int?, complaint: String)
    /// The agent runs at another address than the host has now.
    case elsewhere(String)
  }

  /// A message that waits for the end of the agent's turn.
  struct QueuedMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
  }

  /// How many agents Tern attaches to over a connection.
  ///
  /// Servers usually allow 10 channels, and the terminals need some.
  static let limit = 5

  let id: UUID
  let agent: CodingAgent
  let host: HostRecord
  @ObservationIgnored let shell: ShellSession

  private(set) var link = Link.off
  private(set) var state = AgentState()
  /// The conversation.
  ///
  /// The index of an item is its ID.
  private(set) var items: [AgentItem] = []
  /// What the agent waits for the user to allow.
  private(set) var permissions: [AgentPermission] = []
  private(set) var options: [AgentOption] = []
  private(set) var commands: [AgentCommand] = []
  private(set) var usage: AgentUsage?
  /// The sessions that the agent has saved on the server.
  private(set) var savedSessions: [SavedAgentSession] = []
  private(set) var hasAllSavedSessions = false
  private(set) var queue: [QueuedMessage] = [] {
    didSet {
      guard let record, !record.isDeleted else { return }
      record.queuedMessages = queue.map(\.text)
      try? context.save()
    }
  }
  private(set) var notice: ShellSession.Notice?
  /// When the agent was done, if that was while Tern was away.
  private(set) var finishedAt: Date?
  /// How long thoughts and commands took, by item ID, if Tern was there from start to end.
  private(set) var durations: [Int: Duration] = [:]
  /// Whether the agent goes on without a connection.
  private(set) var isKept = false
  /// Where the agent works, or empty as long as that's not decided.
  private(set) var folder = ""
  /// What the user is writing.
  var draft = ""
  /// When the user last had it on screen.
  @ObservationIgnored var lastShown = Date.distantPast
  /// Lets go of another agent if there are too many on the connection.
  @ObservationIgnored var makeRoom: (() async throws -> Void)?

  /// Nil for a draft.
  @ObservationIgnored private(set) var record: AgentSessionRecord?
  @ObservationIgnored private let context: ModelContext
  /// What the agent was started as, or empty if it has to be started.
  private var holderID = ""
  /// The address of the server that it runs on.
  @ObservationIgnored private var address = ""
  /// The agent's own name for the session, or empty if there is none yet.
  private var sessionID = ""
  private var title = ""
  /// The current or the last attachment to the agent that runs now.
  @ObservationIgnored private var attachment: SSHAgent?
  /// Attaches to the agent and reads from it, until that's over.
  @ObservationIgnored private var reading: Task<Void, Never>?
  /// Ends the agent that ran before.
  @ObservationIgnored private var stopping: Task<Void, Never>?
  /// Whether the agent has told what happened before Tern attached.
  @ObservationIgnored private var isCaughtUp = false
  /// Whether the agent was in the middle of something when Tern last heard of it.
  @ObservationIgnored private var wasBusy = false
  /// When Tern saw items start, for `durations`.
  @ObservationIgnored private var starts: [Int: ContinuousClock.Instant] = [:]

  /// Prepares a new session.
  init(agent: CodingAgent, host: HostRecord, shell: ShellSession, context: ModelContext) {
    id = UUID()
    self.agent = agent
    self.host = host
    self.shell = shell
    self.context = context
  }

  /// Goes on with a session from before.
  init(
    record: AgentSessionRecord,
    host: HostRecord,
    shell: ShellSession,
    context: ModelContext
  ) {
    id = record.recordID
    agent = record.agent
    self.record = record
    self.host = host
    self.shell = shell
    self.context = context
    holderID = record.holderID
    address = record.address
    sessionID = record.sessionID
    title = record.title
    folder = record.folder
    isKept = record.isKept
    queue = record.queuedMessages.map { QueuedMessage(text: $0) }
    state.phase = record.phase
    wasBusy = record.phase.isBusy && !holderID.isEmpty
    if !holderID.isEmpty { shell.usedHolderIDs.insert(holderID) }
  }

  var isDraft: Bool { record == nil }

  var isAttached: Bool { link == .attached }

  /// Whether the agent runs, as far as Tern knows.
  var isRunning: Bool { !holderID.isEmpty }

  /// What to call the session.
  var displayTitle: String { title.isEmpty ? "New session" : title }

  /// The agent's session, once it has one.
  var currentSessionID: String? { sessionID.nonEmpty }

  // MARK: Attaching

  /// Gets the agent on the line, and starts it first if it doesn't run.
  func open() {
    guard reading == nil else { return }
    link = .connecting
    reading = Task {
      await follow()
      reading = nil
    }
  }

  /// Ends the agent and starts it again, with the same session.
  func restart() async {
    link = .connecting
    await letGo()
    stopHolder()
    open()
  }

  /// Lets go of the agent, which goes on if it has tmux.
  func letGo() async {
    reading?.cancel()
    await reading?.value
  }

  /// Called when the connection to the host comes or goes.
  func connectionChanged() {
    guard shell.phase == .connected, case .interrupted(let interruption) = link else { return }
    switch interruption {
    case .lost, .notConnected: open()
    case .failed, .exited, .elsewhere: break
    }
  }

  /// Ends the agent.
  ///
  /// Its session can go on later if the agent saves them.
  func stop() async {
    await letGo()
    stopHolder()
    link = .off
    queue = []
    permissions = []
    state.phase = .idle
    store()
  }

  /// Makes room for another agent.
  ///
  /// This one ends if its session can go on later.
  func rest() async {
    await letGo()
    if state.canLoad, !sessionID.isEmpty { stopHolder() }
  }

  /// Lets go of the agent for good, since the host is about to be deleted.
  func forget() {
    record = nil
    reading?.cancel()
  }

  /// Attaches to the agent and reads from it for as long as that goes well.
  private func follow() async {
    // Once is enough: an agent that disappears again and again has a problem.
    var canStartAgain = true
    while true {
      let started = ContinuousClock.now
      let closing: AgentClosing?
      do {
        closing = try await attach()
      } catch {
        shell.detachAgent(id)
        if Task.isCancelled {
          link = .off
        } else if case .notConnected(let reason)? = error as? Failure {
          link = .interrupted(.notConnected(reason))
        } else if await shell.checkAlive() {
          link = .interrupted(.failed(error.localizedDescription))
        } else {
          link = .interrupted(.lost(lostReason))
        }
        return
      }
      shell.detachAgent(id)
      guard let closing, !Task.isCancelled else {
        attachment?.close()
        link = .off
        return
      }
      wasBusy = state.phase.isBusy
      switch closing {
      case .exited(let status, let complaint):
        permissions = []
        state.phase = .idle
        link = .interrupted(.exited(status: status, complaint: complaint))
        stopHolder()
        return
      case .gone:
        guard address == shell.currentAddress else {
          link = .interrupted(.elsewhere(address))
          return
        }
        stopHolder()
        guard canStartAgain else {
          link = .interrupted(.failed("\(agent.name) doesn't keep running on \(shell.hostName)."))
          return
        }
        canStartAgain = false
        wasBusy = false
      case .detached:
        // Only the channel may be gone. If it's the connection, reconnecting is up to the user.
        guard await shell.checkAlive() else {
          link = Task.isCancelled ? .off : .interrupted(.lost(lostReason))
          return
        }
        guard ContinuousClock.now - started > .seconds(5) else {
          link = .interrupted(.failed("The server closed the channel to \(agent.name)."))
          return
        }
      }
      link = .connecting
    }
  }

  private var lostReason: String {
    if case .lost(let reason) = shell.phase { reason } else { "The connection was closed." }
  }

  private enum Failure: Error {
    case notConnected(String)
  }

  /// Connects, starts the agent if necessary, and passes on what it says.
  ///
  /// - Returns: How that ended, or nil if this task was cancelled.
  /// - Throws: `Failure`, or an error from the connection.
  private func attach() async throws -> AgentClosing? {
    try await connect()
    try await makeRoom?()
    shell.attachAgent(id)
    // Two agents mustn't work on the same session.
    await stopping?.value
    let access = try await shell.agentAccess()
    if holderID.isEmpty { try await start(with: access) }
    let previous = attachment
    let agent = try await access.connection.openAgent(holderID, after: previous)
    attachment = agent
    isCaughtUp = false
    var isFirst = previous == nil
    while let changes = await agent.read() {
      if isFirst { startOver() }
      isFirst = false
      link = .attached
      if let closing = apply(changes) { return closing }
    }
    return nil
  }

  private func connect() async throws {
    if shell.phase == .connected, await shell.checkAlive() { return }
    try Task.checkCancellation()
    if !shell.isLive {
      // In a task of its own: others may want this connection by the time that somebody cancels.
      let shell = shell
      await Task { await shell.connect(openTerminal: false) }.value
    }
    while shell.isBusy { try await Task.sleep(for: .milliseconds(200)) }
    try Task.checkCancellation()
    switch shell.phase {
    case .connected: return
    case .failed(let reason), .disconnected(let reason), .lost(let reason):
      throw Failure.notConnected(reason)
    case .idle, .connecting: throw Failure.notConnected("The connection was closed.")
    }
  }

  /// Starts the agent on the server.
  private func start(with access: ShellSession.AgentAccess) async throws {
    // The host may have a newer path to it by now.
    let agent = shell.agents.all.first { $0.id == agent.id } ?? agent
    let start = AgentStart(
      id: AgentStart.newID(),
      name: agent.name,
      folder: folder.isEmpty ? "~" : folder,
      command: agent.command,
      tmux: access.tmux
    )
    // Written down first. Otherwise nobody would stop it if Tern ended right now.
    if isDraft { shell.updateAgents { $0.leave(start.id, at: access.address) } }
    shell.usedHolderIDs.insert(start.id)
    holderID = start.id
    address = access.address
    isKept = access.tmux != nil
    attachment = nil
    store()
    do {
      _ = try await access.connection.startAgent(start)
    } catch {
      stopHolder()
      throw error
    }
  }

  /// Ends the agent that runs now, right away or at the next connection.
  private func stopHolder() {
    guard !holderID.isEmpty else { return }
    let (holderID, address) = (holderID, address)
    self.holderID = ""
    attachment = nil
    shell.usedHolderIDs.remove(holderID)
    shell.updateAgents { $0.leave(holderID, at: address) }
    store()
    stopping = Task { [stopping, shell] in
      await stopping?.value
      guard shell.phase == .connected, shell.currentAddress == address,
        let access = try? await shell.agentAccess(),
        (try? await access.connection.stopAgents([holderID])) != nil
      else { return }
      shell.updateAgents { $0.forgetLeftovers([holderID]) }
    }
  }

  // MARK: Choosing a session

  /// Starts a new session.
  ///
  /// - Parameter path: The folder to work in. `~` is the user's home.
  /// - Throws: `SSHClientError.folderMissing` if it isn't there, or an error from the connection.
  func begin(in path: String) async throws {
    let access = try await shell.agentAccess()
    folder = try await access.connection.folder(at: path).path
    keep()
    openSession()
  }

  /// Goes on with one of `savedSessions`.
  func resume(_ saved: SavedAgentSession) {
    folder = saved.folder
    sessionID = saved.id
    title = saved.title ?? ""
    keep()
    openSession()
  }

  /// Looks into a folder on the server.
  ///
  /// - Throws: `SSHClientError.folderMissing` if it isn't there, or an error from the connection.
  func browse(_ path: String) async throws -> RemoteFolder {
    try await shell.agentAccess().connection.folder(at: path)
  }

  /// Makes a record of a draft, so that it's there the next time.
  private func keep() {
    if record == nil {
      let record = AgentSessionRecord(agent: agent)
      record.recordID = id
      context.insert(record)
      record.host = host
      self.record = record
    }
    shell.updateAgents { agents in
      agents.use(folder: folder)
      agents.forgetLeftovers([holderID])
    }
    store()
  }

  /// Tells the agent which session to open, unless it has one.
  private func openSession() {
    guard !isDraft, isCaughtUp, state.sessionID == nil, !folder.isEmpty else { return }
    let action: AgentAction =
      sessionID.isEmpty
      ? .newSession(folder: folder) : .loadSession(id: sessionID, folder: folder)
    if attachment?.act(action) == true { state.phase = .opening }
  }

  // MARK: Talking

  /// Sends a message, or keeps it until the agent is done with the last one.
  func send(_ text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    queue.append(QueuedMessage(text: text))
    if link != .attached { open() }
    sendNext()
  }

  /// Takes back a message that wasn't sent yet, to be changed.
  func unqueue(_ message: QueuedMessage) {
    queue.removeAll { $0.id == message.id }
    if draft.isEmpty { draft = message.text }
  }

  private func sendNext() {
    guard link == .attached, state.phase == .ready, let next = queue.first,
      attachment?.act(.prompt(next.text)) == true
    else { return }
    queue.removeFirst()
    finishedAt = nil
    // Until Rust says so itself.
    state.phase = .working
    if title.isEmpty { title = Self.line(from: next.text) }
    store()
  }

  /// Stops what the agent is doing.
  func cancel() { _ = attachment?.act(.cancel) }

  func answer(_ permission: AgentPermission, with option: AgentPermission.Option) {
    guard attachment?.act(.answer(permission: permission.id, option: option.id)) == true else {
      return
    }
    permissions.removeAll { $0.id == permission.id }
  }

  func set(_ option: AgentOption, to value: String) {
    _ = attachment?.act(.setOption(id: option.id, value: value))
  }

  // MARK: Changes

  private func startOver() {
    items = []
    permissions = []
    options = []
    commands = []
    usage = nil
    durations = [:]
    starts = [:]
    state = AgentState()
  }

  /// Takes in what is new in the conversation.
  ///
  /// - Parameter changes: What Rust says.
  /// - Returns: Why there won't be more, if that's so.
  private func apply(_ changes: [AgentChange]) -> AgentClosing? {
    var closing: AgentClosing?
    for change in changes {
      switch change {
      case .reset:
        items = []
        durations = [:]
        starts = [:]
      case .item(let item):
        if items.indices.contains(item.id) {
          items[item.id] = item
        } else {
          items.append(item)
        }
        measure(item)
      case .permissions(let permissions): self.permissions = permissions
      case .options(let options): self.options = options
      case .commands(let commands): self.commands = commands
      case .usage(let usage): self.usage = usage
      case .sessions(let sessions, let isFirst, let isLast):
        savedSessions = (isFirst ? [] : savedSessions) + sessions
        hasAllSavedSessions = isLast
      case .state(let state): take(state)
      case .caughtUp(let quietSeconds): caughtUp(quietSeconds: quietSeconds)
      case .closed(let reason): closing = reason
      }
    }
    // What the connection's end leaves behind is no news from the agent.
    if closing == nil {
      store()
      sendNext()
    }
    return closing
  }

  private func take(_ new: AgentState) {
    if new.phase.isBusy { finishedAt = nil }
    if isCaughtUp, new.phase != state.phase, new.phase.isBusy || state.phase.isBusy {
      record?.updatedAt = .now
    }
    if !new.phase.isBusy { stopMeasuring() }
    state = new
    if let id = new.sessionID { sessionID = id }
    if let title = new.title?.nonEmpty { self.title = title }
    // Without tmux, or after a crash, the session is loaded into another agent.
    if let folder = new.folder?.nonEmpty { self.folder = folder }
  }

  /// The agent has told all that happened before Tern attached.
  private func caughtUp(quietSeconds: Int?) {
    isCaughtUp = true
    if title.isEmpty, case .user(let text)? = items.first?.content { title = Self.line(from: text) }
    let lastWord = quietSeconds.map { Date.now.addingTimeInterval(-TimeInterval($0)) }
    if let lastWord, !items.isEmpty { record?.updatedAt = lastWord }
    if wasBusy {
      if state.phase.isBusy {
        show("Reconnected. \(agent.name) kept working.")
      } else if state.phase == .ready {
        finishedAt = lastWord
        show("Reconnected. \(agent.name) finished while you were away.")
      }
    }
    wasBusy = false
    if isDraft { _ = attachment?.act(.listSessions) }
    if state.problem == nil { openSession() }
  }

  private func show(_ text: String) {
    let notice = ShellSession.Notice(text: text)
    self.notice = notice
    Task {
      try? await Task.sleep(for: .seconds(4))
      if self.notice == notice { self.notice = nil }
    }
  }

  // MARK: Time

  /// Measures how long an item takes, if Tern sees its start and its end.
  private func measure(_ item: AgentItem) {
    guard isCaughtUp, state.phase.isBusy else { return }
    let now = ContinuousClock.now
    switch item.content {
    case .thought:
      if starts[item.id] == nil, item.id == items.count - 1 { starts[item.id] = now }
    case .tool(let tool):
      switch tool.status {
      case .pending: break
      case .running: if starts[item.id] == nil { starts[item.id] = now }
      case .done, .failed, .stopped: finish(item.id, at: now)
      }
    default: break
    }
    // A thought is over once something comes after it.
    for id in starts.keys where id < item.id {
      if case .thought = items[id].content { finish(id, at: now) }
    }
  }

  private func finish(_ id: Int, at now: ContinuousClock.Instant) {
    guard let start = starts[id], durations[id] == nil else { return }
    durations[id] = now - start
  }

  private func stopMeasuring() {
    let now = ContinuousClock.now
    for id in starts.keys { finish(id, at: now) }
  }

  // MARK: The record

  /// Writes down what the list needs, so it's right without a connection too.
  private func store() {
    guard let record, !record.isDeleted else { return }
    func set<Value: Equatable>(
      _ path: ReferenceWritableKeyPath<AgentSessionRecord, Value>,
      _ value: Value
    ) {
      // Every write reaches the views and the database, even one that changes nothing.
      if record[keyPath: path] != value { record[keyPath: path] = value }
    }
    set(\.holderID, holderID)
    set(\.isKept, isKept)
    set(\.address, address)
    set(\.sessionID, sessionID)
    set(\.title, title)
    set(\.folder, folder)
    // Before that, what's in there says more.
    if isCaughtUp || holderID.isEmpty {
      set(\.phaseRaw, state.phase.rawValue)
      set(\.preview, AgentText.preview(items: items, permissions: permissions, phase: state.phase))
    }
    if record.hasChanges { try? context.save() }
  }

  /// The first line of a text, short enough for a title.
  private static func line(from text: String) -> String {
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    return line.count > 80 ? line.prefix(79) + "…" : line
  }
}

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

  /// How long ago something was, in very few words.
  static func age(of date: Date, at now: Date) -> String {
    let minutes = Int(now.timeIntervalSince(date) / 60)
    return switch minutes {
    case ..<1: "now"
    case ..<60: "\(minutes) min"
    case ..<(24 * 60): "\(minutes / 60) hr. ago"
    default: date.formatted(.dateTime.month(.abbreviated).day())
    }
  }

  /// A path with `~` for the user's home, as far as that can be told from the path.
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
