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

  /// Why Tern isn't attached to the agent any more.
  enum Interruption: Equatable {
    /// The connection went away, with the reason for the user.
    case lost(String)
    /// Tern couldn't connect to the host.
    case notConnected(String)
    /// Tern couldn't start the agent or attach to it.
    case failed(String)
    /// The agent ended by itself.
    ///
    /// The complaint is the last that it wrote to stderr.
    case exited(status: Int?, complaint: String)
    /// The agent runs at another address than the host has now.
    case elsewhere(String)
    /// Somebody else talks to the agent now, with Tern on another device, say.
    case taken
  }

  /// How many agents Tern attaches to over a connection.
  ///
  /// Servers usually allow 10 channels, and the terminals need some.
  static let maxAttachedCount = 5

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
  /// Whether `items` are from an agent that is gone.
  ///
  /// They stay on the screen until the next agent has loaded the session.
  @ObservationIgnored private var hasOldItems = false
  /// What the agent waits for the user to allow.
  private(set) var permissions: [AgentPermission] = []
  private(set) var options: [AgentOption] = []
  private(set) var commands: [AgentCommand] = []
  private(set) var usage: AgentUsage?
  /// The sessions that the agent has saved on the server.
  private(set) var savedSessions: [SavedAgentSession] = []
  private(set) var hasAllSavedSessions = false

  /// What the user wrote and the agent may not have yet.
  ///
  /// One that is on its way stays in here: Tern may end before it arrives.
  private var messages: [AgentMessage] = [] {
    didSet {
      guard messages != oldValue, let record, !record.isDeleted else { return }
      record.messages = messages
      try? context.save()
    }
  }
  /// The message that is on its way to the agent that runs now.
  private var sendingID: UUID?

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
  @ObservationIgnored private let makeRoom: (ShellSession) async throws -> Void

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
  ///
  /// - Parameters:
  ///   - agent: The agent to start.
  ///   - host: Where it runs.
  ///   - shell: The host's connection.
  ///   - context: Where the record goes.
  ///   - makeRoom: Lets go of another agent on that connection, since it has too many.
  init(
    agent: CodingAgent,
    host: HostRecord,
    shell: ShellSession,
    context: ModelContext,
    makeRoom: @escaping (ShellSession) async throws -> Void
  ) {
    id = UUID()
    self.agent = agent
    self.host = host
    self.shell = shell
    self.context = context
    self.makeRoom = makeRoom
  }

  /// Goes on with a session from before.
  ///
  /// - Parameters:
  ///   - record: What is known about it.
  ///   - host: Where its agent runs.
  ///   - shell: The host's connection.
  ///   - context: Where the record is.
  ///   - makeRoom: Lets go of another agent on that connection, since it has too many.
  init(
    record: AgentSessionRecord,
    host: HostRecord,
    shell: ShellSession,
    context: ModelContext,
    makeRoom: @escaping (ShellSession) async throws -> Void
  ) {
    id = record.recordID
    agent = record.agent
    self.record = record
    self.host = host
    self.shell = shell
    self.context = context
    self.makeRoom = makeRoom
    holderID = record.holderID
    address = record.address
    sessionID = record.sessionID
    title = record.title
    folder = record.folder
    isKept = record.isKept
    messages = record.messages
    state.phase = record.phase
    wasBusy = record.phase.isBusy && !holderID.isEmpty
    if !holderID.isEmpty { shell.usedHolderIDs.insert(holderID) }
  }

  /// What the user wrote while the agent was busy.
  var queue: [AgentMessage] { messages.filter { $0.id != sendingID } }

  /// Whether the conversation can go on after Tern has let go of the agent.
  var canRest: Bool { isKept || (state.canLoad && !sessionID.isEmpty) }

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
    if shell.phase == .connected { shell.attachAgent(id) }
    reading = Task {
      await follow()
      reading = nil
    }
  }

  /// Ends the agent and starts it again, with the same session.
  func restart() async {
    link = .connecting
    await end()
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
    case .failed, .exited, .elsewhere, .taken: break
    }
  }

  /// Ends the agent.
  ///
  /// Its session can go on later if the agent saves them.
  func stop() async {
    await end()
    link = .off
    messages = []
    permissions = []
    state.phase = .idle
    store()
  }

  /// Lets go of the agent and ends it, over a connection that stays for that.
  private func end() async {
    let hold = UUID()
    if shell.phase == .connected { shell.attachAgent(hold) }
    await letGo()
    stopHolder()
    shell.detachAgent(hold)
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
    // Not before it's over: without tabs, the connection ends once no agent needs it.
    defer {
      shell.freeAgentSlot(id)
      shell.detachAgent(id)
    }
    // Once is enough: an agent that disappears again and again has a problem.
    var canStartAgain = true
    while true {
      let started = ContinuousClock.now
      let closing: AgentClosing?
      do {
        closing = try await attach()
      } catch {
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
        // It may be what ended the agent. So whether to send it again is up to the user.
        if let message = messages.first(where: { $0.id == sendingID }) { unqueue(message) }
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
      case .taken:
        // What came last may belong to a message from the other device, so the next attachment
        // starts over. That also shows whether the message that was on its way got there.
        attachment = nil
        sendingID = nil
        link = .interrupted(.taken)
        return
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
    while !shell.takeAgentSlot(id) { try await makeRoom(shell) }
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

  /// Connects to the host if necessary, or waits for the connection that somebody else opens.
  ///
  /// - Throws: `Failure.notConnected` if that fails, or a `CancellationError`.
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
  ///
  /// - Parameter access: The connection to start it on, and the tmux to keep it in.
  /// - Throws: `SSHClientError.folderMissing` if its folder isn't there, or an error from the
  ///   connection.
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
    if isDraft { shell.updateAgents { $0.addLeftover(start.id, at: access.address) } }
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
    // Nothing shows that it got there, so the next agent gets it.
    sendingID = nil
    shell.usedHolderIDs.remove(holderID)
    shell.updateAgents { $0.addLeftover(holderID, at: address) }
    store()
    // The connection stays for this, even if nothing else needs it.
    let hold = UUID()
    if shell.phase == .connected { shell.attachAgent(hold) }
    stopping = Task { [stopping, shell] in
      defer { shell.detachAgent(hold) }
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
  /// - Parameter folder: The full path of the folder to work in.
  func begin(in folder: String) {
    self.folder = folder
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
  /// - Parameter path: The folder. `~` is the user's home.
  /// - Returns: The folder with its full path.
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
    messages.append(AgentMessage(text: text))
    if link != .attached { open() }
    sendNext()
  }

  /// Takes back a message that wasn't sent yet, to be changed.
  func unqueue(_ message: AgentMessage) {
    messages.removeAll { $0.id == message.id }
    if draft.isEmpty { draft = message.text }
  }

  private func sendNext() {
    guard link == .attached, state.phase == .ready, let next = queue.first,
      attachment?.act(.prompt(id: next.id.uuidString, text: next.text)) == true
    else { return }
    sendingID = next.id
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
    hasOldItems = true
    permissions = []
    options = []
    commands = []
    usage = nil
    state = AgentState()
  }

  private func clearItems() {
    hasOldItems = false
    items = []
    durations = [:]
    starts = [:]
  }

  /// Takes in what is new in the conversation.
  ///
  /// - Parameter changes: What Rust says.
  /// - Returns: Why there won't be more, if that's so.
  private func apply(_ changes: [AgentChange]) -> AgentClosing? {
    var closing: AgentClosing?
    for change in changes {
      switch change {
      case .reset: clearItems()
      case .item(let item):
        if hasOldItems { clearItems() }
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
      case .received(let prompts):
        messages.removeAll { prompts.contains($0.id.uuidString) }
        if let id = sendingID, prompts.contains(id.uuidString) { sendingID = nil }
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

  /// Takes over what the agent says about the session.
  private func take(_ new: AgentState) {
    // A session that is open and has no items is empty.
    if hasOldItems, new.phase == .ready || new.phase.isBusy { clearItems() }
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

  /// Called when the agent has told all that happened before Tern attached.
  ///
  /// - Parameter quietSeconds: How long ago the agent wrote something, or nil if the server can't
  ///   tell.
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
