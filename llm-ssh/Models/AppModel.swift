import Foundation
import Observation
import SwiftData
import SwiftUI

enum AppTab: Hashable { case hosts, agents, tasks, keys }

enum HostRoute: Hashable {
  case terminal(HostRecord)
  case group(HostGroupRecord)
  case allHosts
}

enum HostEditorTarget: Identifiable {
  case new(group: HostGroupRecord?)
  case edit(HostRecord)

  var id: AnyHashable {
    switch self {
    case .new: AnyHashable("new")
    case .edit(let host): AnyHashable(host.persistentModelID)
    }
  }
}

/// Navigation and session state.
///
/// Hosts, groups and keys live in SwiftData; settings in AppSettings.
@Observable
final class AppModel {
  let settings: AppSettings

  var selectedTab: AppTab = .hosts
  var hostPath: [HostRoute] = []
  var hostEditor: HostEditorTarget?
  var hostPendingDeletion: HostRecord?

  var taskPath: [UUID] = []
  /// Tasks running in this launch, by task ID.
  ///
  /// Finished ones stay so their screen stays live.
  private(set) var runners: [UUID: TaskRunner] = [:]

  /// The IDs of the agent sessions on screen.
  var agentPath: [UUID] = []
  /// Whether the sheet for a new agent session is there.
  var isStartingAgent = false
  /// The new agent session in that sheet, once host and agent are chosen.
  private(set) var agentDraft: AgentSession?
  /// Sessions with coding agents that were opened in this launch, by the ID of their record.
  private(set) var agentSessions: [UUID: AgentSession] = [:]

  /// SSH sessions by host.
  ///
  /// Kept after leaving the screen so the shell keeps running.
  private(set) var sessions: [PersistentIdentifier: ShellSession] = [:]
  /// The AI assistant per host, kept so a conversation survives closing the sheet.
  @ObservationIgnored private var assistants: [PersistentIdentifier: AssistantSession] = [:]
  @ObservationIgnored let context: ModelContext
  @ObservationIgnored private let backgroundHold: BackgroundHold
  @ObservationIgnored private var scenePhase = ScenePhase.active

  init(
    settings: AppSettings,
    context: ModelContext,
    backgroundHold: BackgroundHold = BackgroundHold()
  ) {
    self.settings = settings
    self.context = context
    self.backgroundHold = backgroundHold
    TaskRecord.markInterrupted(in: context)
  }

  // MARK: Hosts

  func open(_ host: HostRecord) {
    host.lastConnectedAt = .now
    let session = shellSession(for: host)
    if !session.isLive {
      Task { await session.connect() }
    } else {
      // A task may have connected it without a terminal.
      session.openTabs()
    }
    hostPath.append(.terminal(host))
  }

  func shellSession(for host: HostRecord) -> ShellSession {
    if let existing = sessions[host.persistentModelID] { return existing }
    let session = ShellSession(host: host, context: context) { [settings] in
      settings.scrollbackLimit
    }
    session.onPhaseChange = { [weak self, weak session] in
      guard let self, let session else { return }
      updateBackgroundHold()
      reattachAgents(on: session)
    }
    sessions[host.persistentModelID] = session
    return session
  }

  func assistant(for host: HostRecord) -> AssistantSession {
    if let existing = assistants[host.persistentModelID] {
      existing.update(host: host)
      return existing
    }
    let assistant = AssistantSession(host: host, shell: shellSession(for: host), settings: settings)
    assistants[host.persistentModelID] = assistant
    return assistant
  }

  func isLive(_ host: HostRecord) -> Bool {
    sessions[host.persistentModelID]?.isLive ?? false
  }

  /// How many tabs are open on a live host, or run on in tmux on another.
  func tabCount(for host: HostRecord) -> Int {
    // A task connects without opening any.
    guard let session = sessions[host.persistentModelID], session.isLive, !session.tabs.isEmpty
    else { return host.keptTabs.count(at: host.address) }
    return session.tabs.count
  }

  /// The app came to the foreground or left it.
  func scenePhaseChanged(to phase: ScenePhase) {
    scenePhase = phase
    if phase != .background { backgroundHold.renew() }
    updateBackgroundHold()
    guard phase == .active else { return }
    // Sockets may have died while iOS had the app suspended.
    for session in sessions.values {
      Task {
        await session.checkAlive()
        // That can take a while. If the user has left again, the next return takes care of it.
        guard scenePhase == .active else { return }
        await session.reconnectIfLost()
      }
    }
  }

  /// Holds off suspension while a session is live and the app isn't active.
  ///
  /// That starts at `.inactive`, before the app is in the background: Apple says to ask early.
  private func updateBackgroundHold() {
    backgroundHold.update(
      isWanted: scenePhase != .active && sessions.values.contains(where: \.isLive)
    )
  }

  func popRoute() {
    if !hostPath.isEmpty { hostPath.removeLast() }
  }

  func delete(_ host: HostRecord, in context: ModelContext) {
    let id = host.persistentModelID
    hostPath.removeAll { route in
      if case .terminal(let open) = route { return open.persistentModelID == id }
      return false
    }
    assistants[id]?.reset()
    for (sessionID, agent) in agentSessions where agent.host === host {
      agent.forget()
      agentSessions[sessionID] = nil
      agentPath.removeAll { $0 == sessionID }
    }
    if agentDraft?.host === host {
      agentDraft?.forget()
      agentDraft = nil
    }
    sessions[id]?.disconnect()
    sessions[id] = nil
    assistants[id] = nil
    context.delete(host)
    try? context.save()
  }

  // MARK: Coding agents

  /// The session of a record, or nil if its host is gone.
  func agentSession(for record: AgentSessionRecord) -> AgentSession? {
    if let existing = agentSessions[record.recordID] { return existing }
    guard let host = record.host else { return nil }
    let session = AgentSession(
      record: record,
      host: host,
      shell: shellSession(for: host),
      context: context,
      makeRoom: roomMaker
    )
    agentSessions[session.id] = session
    return session
  }

  /// Whether Tern hears from the agent of a session right now.
  func isAttached(_ record: AgentSessionRecord) -> Bool {
    agentSessions[record.recordID]?.isAttached ?? false
  }

  /// Shows a session in the Agents tab, and gets its agent on the line.
  func openAgentSession(_ record: AgentSessionRecord) {
    guard let session = agentSession(for: record) else { return }
    show(session)
    session.open()
  }

  private func show(_ session: AgentSession) {
    selectedTab = .agents
    agentPath = [session.id]
  }

  /// Prepares a session with an agent, without starting it.
  func makeAgentSession(with agent: CodingAgent, on host: HostRecord) -> AgentSession {
    AgentSession(
      agent: agent,
      host: host,
      shell: shellSession(for: host),
      context: context,
      makeRoom: roomMaker
    )
  }

  /// Starts an agent for a new session, so that it can say which sessions it has saved.
  func draftAgentSession(with agent: CodingAgent, on host: HostRecord) {
    if let agentDraft, agentDraft.host === host, agentDraft.agent == agent { return }
    dropAgentDraft()
    let draft = makeAgentSession(with: agent, on: host)
    agentDraft = draft
    draft.open()
  }

  func dropAgentDraft() {
    guard let draft = agentDraft else { return }
    agentDraft = nil
    Task { await draft.stop() }
  }

  /// Makes a session of the draft, and shows it.
  ///
  /// - Parameter folder: Where the agent works. `~` is the user's home.
  /// - Throws: `SSHClientError.folderMissing` if it isn't there, or an error from the connection.
  func startAgentSession(in folder: String) async throws {
    guard let draft = agentDraft else { return }
    let path = try await draft.browse(folder).path
    // The user may have cancelled meanwhile, and that has stopped the agent.
    guard agentDraft === draft else { return }
    draft.begin(in: path)
    keepAgentDraft(draft)
  }

  /// Goes on with a session that the draft's agent has saved.
  func resumeAgentSession(_ saved: SavedAgentSession) {
    guard let draft = agentDraft else { return }
    let known = draft.host.agentSessions?.first {
      $0.agentID == draft.agent.id && $0.sessionID == saved.id
    }
    if let known {
      isStartingAgent = false
      dropAgentDraft()
      openAgentSession(known)
      return
    }
    draft.resume(saved)
    keepAgentDraft(draft)
  }

  private func keepAgentDraft(_ draft: AgentSession) {
    agentDraft = nil
    agentSessions[draft.id] = draft
    isStartingAgent = false
    show(draft)
  }

  /// Ends a session's agent and takes the session out of Tern.
  ///
  /// The agent keeps what it has saved.
  func remove(_ record: AgentSessionRecord) {
    let id = record.recordID
    let session = agentSession(for: record)
    agentPath.removeAll { $0 == id }
    agentSessions[id] = nil
    Task {
      await session?.stop()
      session?.forget()
      context.delete(record)
      try? context.save()
    }
  }

  /// Opens a terminal on a host, and types a command there that only the user runs.
  ///
  /// - Parameters:
  ///   - command: The command, in a single line.
  ///   - host: The host.
  func type(_ command: String, on host: HostRecord) {
    let shell = shellSession(for: host)
    let isNew = shell.tabs.isEmpty
    selectedTab = .hosts
    hostPath = []
    open(host)
    if !isNew { shell.newTab() }
    // A line break would run it, and other control characters could do anything.
    guard !command.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    else { return }
    Task {
      let tab = shell.selectedTabID
      for _ in 0..<100 {
        try? await Task.sleep(for: .milliseconds(200))
        guard tab == nil || shell.selectedTabID == tab else { return }
        if shell.selectedTab?.isRunning == true, shell.insertCommand(command) == .inserted {
          return
        }
      }
    }
  }

  /// Attaches to the agents on a connection that is new.
  ///
  /// Those that were in the middle of something come back by themselves, to say whether they need
  /// the user.
  private func reattachAgents(on shell: ShellSession) {
    guard shell.phase == .connected else { return }
    agentDraft?.connectionChanged()
    let attaching = agentSessions.values.filter { $0.shell === shell }
    for session in attaching { session.connectionChanged() }
    guard let host: HostRecord = context.registeredModel(for: shell.hostID), !host.isDeleted else {
      return
    }
    let busy = (host.agentSessions ?? [])
      .filter { $0.phase.isBusy && !$0.holderID.isEmpty && $0.address == shell.currentAddress }
      .sorted { $0.updatedAt > $1.updatedAt }
    for record in busy.prefix(AgentSession.maxAttachedCount) {
      guard let session = agentSession(for: record), session.link != .interrupted(.taken) else {
        continue
      }
      session.open()
    }
  }

  /// `makeRoom` for sessions, which don't keep this model alive.
  private var roomMaker: (ShellSession) async throws -> Void {
    { [weak self] shell in
      guard let self else { throw CancellationError() }
      try await makeRoom(on: shell)
    }
  }

  /// Lets go of an agent that has nothing to do, since too many are on a connection.
  ///
  /// Not of one that would lose its conversation.
  ///
  /// - Parameter shell: The connection.
  /// - Throws: `TooManyAgents` if all have to stay.
  private func makeRoom(on shell: ShellSession) async throws {
    let sessions = agentSessions.values.filter { $0.shell === shell && shell.hasAgentSlot($0.id) }
    let resting = sessions.filter {
      $0.isAttached && $0.state.phase == .ready && $0.queue.isEmpty && $0.canRest
        && $0.id != agentPath.last
    }
    if let oldest = resting.min(by: { $0.lastShown < $1.lastShown }) {
      await oldest.rest()
    } else if sessions.contains(where: { !$0.isAttached }) {
      // That one may turn out to have nothing to do.
      try await Task.sleep(for: .milliseconds(200))
    } else {
      throw TooManyAgents(hostName: shell.hostName)
    }
  }

  struct TooManyAgents: LocalizedError {
    let hostName: String

    var errorDescription: String? {
      "\(AgentSession.maxAttachedCount) agents are in use on \(hostName). Wait for one, or stop it."
    }
  }

  // MARK: Tasks

  /// Starts a task: Claude picks the hosts and works through it.
  ///
  /// Opens it in the Tasks tab.
  func startTask(_ prompt: String) {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    let record = TaskRecord(prompt: text)
    context.insert(record)
    let runner = TaskRunner(record: record, settings: settings, context: context) {
      [unowned self] host in
      shellSession(for: host)
    }
    runners[runner.id] = runner
    try? context.save()
    selectedTab = .tasks
    taskPath = [runner.id]
    runner.start()
  }

  func runner(for id: UUID) -> TaskRunner? {
    runners[id]
  }

  func deleteTask(_ record: TaskRecord) {
    let id = record.taskID
    runners[id]?.stop()
    runners[id] = nil
    taskPath.removeAll { $0 == id }
    context.delete(record)
    try? context.save()
  }
}
