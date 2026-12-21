import Foundation
import Observation
import SwiftData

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

/// Navigation and session state. Hosts, groups and keys live in SwiftData; settings in AppSettings.
@Observable
final class AppModel {
    let settings: AppSettings

    var selectedTab: AppTab = .hosts
    var hostPath: [HostRoute] = []
    var hostEditor: HostEditorTarget?
    var hostPendingDeletion: HostRecord?

    var task = MockData.freeSpaceTask

    /// SSH sessions by host. Kept after leaving the screen so the shell keeps running.
    private(set) var sessions: [PersistentIdentifier: ShellSession] = [:]
    /// The AI assistant per host, kept so a conversation survives closing the sheet.
    @ObservationIgnored private var assistants: [PersistentIdentifier: AssistantSession] = [:]
    @ObservationIgnored let context: ModelContext
    /// Bumped whenever the mock run is rescheduled, so stale timers do nothing.
    @ObservationIgnored private var runGeneration = 0

    init(settings: AppSettings, context: ModelContext) {
        self.settings = settings
        self.context = context
    }

    // MARK: Hosts

    func open(_ host: HostRecord) {
        host.lastConnectedAt = .now
        let session = shellSession(for: host)
        if !session.isLive {
            Task { await session.connect() }
        }
        hostPath.append(.terminal(host))
    }

    func shellSession(for host: HostRecord) -> ShellSession {
        if let existing = sessions[host.persistentModelID] { return existing }
        let session = ShellSession(host: host, context: context)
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

    func tabCount(for host: HostRecord) -> Int {
        guard let session = sessions[host.persistentModelID], session.isLive else { return 0 }
        return session.tabs.count
    }

    /// The app is back in the foreground: sockets may have died while iOS had it suspended.
    func sceneBecameActive() {
        for session in sessions.values {
            Task { await session.checkAlive() }
        }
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

    // MARK: Agent task (simulated)

    func startTask(_ prompt: String, hostNames: [String]) {
        task = MockData.plannedTask(for: prompt, hostNames: hostNames)
        selectedTab = .tasks
        scheduleAdvance()
    }

    func resetTask() {
        runGeneration += 1
        task = MockData.freeSpaceTask
    }

    func tickClock() {
        if task.state == .running { task.elapsed += 1 }
    }

    func togglePause() {
        switch task.state {
        case .running:
            task.state = .paused
            runGeneration += 1
        case .paused:
            task.state = .running
            scheduleAdvance()
        case .stopped, .finished:
            break
        }
    }

    func stopTask() {
        runGeneration += 1
        task.state = .stopped
        for index in task.steps.indices where task.steps[index].state == .running {
            task.steps[index].state = .skipped
            task.steps[index].detail = "Stopped"
        }
    }

    func approvePendingStep() {
        guard let index = task.steps.firstIndex(where: { $0.state == .needsApproval }) else { return }
        let time = Date.now.formatted(date: .omitted, time: .shortened)
        let done = task.steps[index].doneDetail ?? "Done"
        task.steps[index].state = .done
        task.steps[index].detail = "\(done) · you approved at \(time)"
        task.steps[index].detailIsSuccess = true
        setHosts(task.steps[index].hosts, to: .done)
        scheduleAdvance(after: 0.6)
    }

    func skipPendingStep(reason: String) {
        guard let index = task.steps.firstIndex(where: { $0.state == .needsApproval }) else { return }
        task.steps[index].state = .skipped
        task.steps[index].detail = reason
        task.steps[index].detailIsSuccess = false
        setHosts(task.steps[index].hosts, to: .pending)
        scheduleAdvance(after: 0.6)
    }

    private func scheduleAdvance(after seconds: Double = 1.4) {
        runGeneration += 1
        let generation = runGeneration
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard generation == runGeneration else { return }
            advance()
        }
    }

    /// Finishes the running step, then starts the next one or stops at an approval.
    private func advance() {
        guard task.state == .running else { return }
        if let index = task.steps.firstIndex(where: { $0.state == .running }) {
            task.steps[index].state = .done
            if let done = task.steps[index].doneDetail {
                task.steps[index].detail = done
                task.steps[index].detailIsSuccess = true
            }
            setHosts(task.steps[index].hosts, to: .done)
        }
        guard !task.steps.contains(where: { $0.state == .needsApproval }) else { return }
        guard let next = task.steps.firstIndex(where: { $0.state == .pending }) else {
            task.state = .finished
            return
        }
        if task.steps[next].change != nil {
            task.steps[next].state = .needsApproval
            setHosts(task.steps[next].hosts, to: .waiting)
        } else {
            task.steps[next].state = .running
            setHosts(task.steps[next].hosts, to: .running)
            scheduleAdvance()
        }
    }

    private func setHosts(_ names: [String], to state: HostRunState) {
        for index in task.hosts.indices where names.contains(task.hosts[index].name) {
            task.hosts[index].state = state
        }
    }
}
