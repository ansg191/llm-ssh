import Foundation
import Observation
import SwiftData
import SwiftUI

enum AppTab: Hashable { case hosts, tasks, keys }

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
    let session = ShellSession(host: host, context: context)
    session.onPhaseChange = { [weak self] in self?.updateBackgroundHold() }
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
    guard let session = sessions[host.persistentModelID], session.isLive else {
      return host.keptTabs.count
    }
    // A task connects without opening any.
    return session.tabs.isEmpty ? host.keptTabs.count : session.tabs.count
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
    sessions[id]?.disconnect()
    sessions[id] = nil
    assistants[id] = nil
    context.delete(host)
    try? context.save()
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
