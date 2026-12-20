import Foundation
import Observation

enum AppTab: Hashable { case hosts, tasks, keys }

/// App-wide mock state. Every action changes in-memory data only.
@Observable
final class AppModel {
    var selectedTab: AppTab = .hosts
    var hostPath: [Host] = []

    var hosts = MockData.hosts
    var groups = MockData.groups

    var identities = MockData.identities
    var defaultIdentityID: UUID?
    var provider = MockData.providers[0]
    var offlineFallback = MockData.offlineFallbacks[0]
    var autoRunReadOnly = true
    var biometricsForSudo = true
    var redactSecrets = true
    var agentOnProd = false

    var task = MockData.freeSpaceTask

    @ObservationIgnored private var sessions: [UUID: TerminalSession] = [:]
    /// Bumped whenever the mock run is rescheduled, so stale timers do nothing.
    @ObservationIgnored private var runGeneration = 0

    init() {
        defaultIdentityID = identities.first?.id
    }

    // MARK: Hosts

    func session(for host: Host) -> TerminalSession {
        if let existing = sessions[host.id] { return existing }
        let session = TerminalSession(host: host, model: self)
        sessions[host.id] = session
        return session
    }

    func host(matching query: String) -> Host? {
        hosts.first {
            $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame
                || $0.address.localizedCaseInsensitiveCompare(query) == .orderedSame
        }
    }

    /// The Hosts search field: a host name connects, anything else becomes a task.
    func connectOrStartTask(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if let host = host(matching: query) {
            hostPath.append(host)
        } else {
            startTask(query)
        }
    }

    func addHost(name: String, address: String, osIndex: Int, group: String) {
        let os = MockData.operatingSystems[osIndex]
        hosts.append(Host(
            name: name, badge: os.badge, tint: os.tint, address: address,
            os: os.name, status: .lastSeen("Never"), group: group
        ))
    }

    // MARK: Keys

    func renew(_ identity: Identity) {
        guard let index = identities.firstIndex(where: { $0.id == identity.id }) else { return }
        identities[index].detail = "renewing…"
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            identities[index].detail = "expires in 12h 0m · auto-renew"
        }
    }

    // MARK: Agent task (simulated)

    func startTask(_ prompt: String) {
        task = MockData.plannedTask(for: prompt, hosts: hosts)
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
