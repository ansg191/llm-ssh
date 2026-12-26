import ClaudeForFoundationModels
import Foundation
import FoundationModels
import LocalAuthentication
import Observation
import SwiftData

/// Runs one task: Claude picks the hosts, Tern connects to them, then an agent works through a
/// live plan, running commands on several hosts at once. Each command is approved once for all
/// its hosts, under the same rules as the assistant (read-only auto-run, the safety check, Face
/// ID for sudo and deletes, no production hosts unless allowed).
@Observable
final class TaskRunner {
    let id: UUID
    private(set) var snapshot: TaskSnapshot {
        didSet { record.store(snapshot) }
    }
    /// Every host the task could use, for the confirm step.
    private(set) var eligibleHosts: [TaskHost] = []
    /// The session being connected, so the task screen can show its host key prompt.
    private(set) var connectingShell: ShellSession?

    @ObservationIgnored private let record: TaskRecord
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let sessionFor: (HostRecord) -> ShellSession
    @ObservationIgnored private let safety: SafetyChecker
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var shells: [String: ShellSession] = [:]
    @ObservationIgnored private var decisions: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var hostConfirmation: CheckedContinuation<[String]?, Never>?
    @ObservationIgnored private var pauseWaiters: [CheckedContinuation<Void, Never>] = []

    init(record: TaskRecord, settings: AppSettings, context: ModelContext, sessionFor: @escaping (HostRecord) -> ShellSession) {
        id = record.taskID
        self.record = record
        self.settings = settings
        self.context = context
        self.sessionFor = sessionFor
        safety = SafetyChecker(settings: settings)
        snapshot = TaskSnapshot(prompt: record.prompt, title: record.prompt)
        record.store(snapshot)
    }

    func start() {
        guard task == nil else { return }
        task = Task { await run() }
    }

    // MARK: User actions

    func confirmHosts(_ names: [String]) {
        hostConfirmation?.resume(returning: names)
        hostConfirmation = nil
    }

    func decide(_ commandID: UUID, run: Bool) {
        decisions.removeValue(forKey: commandID)?.resume(returning: run)
    }

    func togglePause() {
        switch snapshot.phase {
        case .running:
            snapshot.phase = .paused
        case .paused:
            snapshot.phase = .running
            let waiters = pauseWaiters
            pauseWaiters = []
            for waiter in waiters { waiter.resume() }
        default:
            break
        }
    }

    func stop() {
        guard snapshot.isActive else { return }
        task?.cancel()
        finish(.stopped)
        releaseWaiters()
    }

    // MARK: Running

    private func run() async {
        do {
            guard AIBackend.hasClaude(settings),
                  let model = try AIBackend.claudeModel(settings.model(for: .tasks), settings: settings)
            else {
                finish(.failed("Tasks need Claude. Add an Anthropic API key in Keys → AI provider."))
                return
            }
            guard try await chooseHosts(using: model) else { return }
            try await connectHosts()
            guard snapshot.isActive else { return }

            snapshot.phase = .running
            let bridge = TaskBridge(self)
            let session = LanguageModelSession(
                model: model,
                tools: [UpdatePlanTool(bridge: bridge), RunTaskCommandTool(bridge: bridge), ConnectTool(bridge: bridge)],
                instructions: Prompt.tasksInstructions.text(
                    snapshot.hosts.map(\.promptLine).joined(separator: "\n"),
                    eligibleHosts.filter { host in !snapshot.hosts.contains { $0.name == host.name } }
                        .map(\.promptLine).joined(separator: "\n").nonEmpty ?? Prompt.connectNone.text()
                )
            )
            let response = try await session.respond(to: Prompt.tasksRequest.text(snapshot.prompt))
            guard snapshot.isActive else { return }
            snapshot.summary = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(.finished)
        } catch {
            guard snapshot.isActive else { return }
            finish(Task.isCancelled || error is CancellationError ? .stopped : .failed(AIBackend.describe(error)))
        }
    }

    private func finish(_ phase: TaskSnapshot.Phase) {
        snapshot.phase = phase
        snapshot.endedAt = .now
        for index in snapshot.commands.indices {
            switch snapshot.commands[index].state {
            case .checking, .awaitingApproval: snapshot.commands[index].state = .rejected
            default: break
            }
        }
        for index in snapshot.hosts.indices where snapshot.hosts[index].status == .running {
            snapshot.hosts[index].status = .ready
        }
        connectingShell = nil
        try? context.save()
    }

    private func releaseWaiters() {
        for (_, decision) in decisions { decision.resume(returning: false) }
        decisions = [:]
        hostConfirmation?.resume(returning: nil)
        hostConfirmation = nil
        let waiters = pauseWaiters
        pauseWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Claude picks the hosts and a title; the user checks them first when the setting says so.
    /// False when the task can't go on.
    private func chooseHosts(using model: ClaudeLanguageModel) async throws -> Bool {
        let records = (try? context.fetch(FetchDescriptor<HostRecord>(sortBy: [SortDescriptor(\.name)]))) ?? []
        // Production hosts stay out unless the user lets the agent run on them.
        let candidates = records.filter { settings.agentOnProd || !$0.effectiveIsProd }
        guard !candidates.isEmpty else {
            finish(.failed(records.isEmpty
                ? "Add a host first, then describe the task."
                : "All your hosts are marked production, and the agent isn't allowed on them. You can allow it in Keys → AI."))
            return false
        }
        eligibleHosts = candidates.map(TaskHost.init)

        let session = LanguageModelSession(model: model, instructions: Prompt.tasksSetupInstructions.text())
        let setup = try await session.respond(
            to: Prompt.tasksSetupRequest.text(eligibleHosts.map(\.promptLine).joined(separator: "\n"), snapshot.prompt),
            generating: TaskSetup.self
        ).content
        let title = setup.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { snapshot.title = title }
        var chosen = eligibleHosts.filter { host in
            setup.hosts.contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(host.name) == .orderedSame }
        }

        if settings.confirmTaskHosts || chosen.isEmpty {
            snapshot.hosts = chosen
            snapshot.phase = .confirmingHosts
            guard let names = await withCheckedContinuation({ hostConfirmation = $0 }), snapshot.isActive else {
                if snapshot.isActive { finish(.stopped) }
                return false
            }
            chosen = eligibleHosts.filter { names.contains($0.name) }
            guard !chosen.isEmpty else {
                finish(.stopped)
                return false
            }
        }
        snapshot.hosts = chosen
        return true
    }

    /// Connects one host at a time, so Face ID and host key prompts come one by one.
    private func connectHosts() async throws {
        snapshot.phase = .connecting
        for host in snapshot.hosts {
            try Task.checkCancellation()
            _ = await connect(host.name)
        }
        // Stopped while the last host was connecting. That's no failure.
        try Task.checkCancellation()
        if !snapshot.hosts.contains(where: \.isReady) {
            finish(.failed(snapshot.hosts.count == 1
                ? "Couldn't connect to \(snapshot.hosts[0].name)."
                : "Couldn't connect to any of the hosts."))
        }
    }

    /// Connects or reconnects one of the task's hosts and records how it went. Nil when connected,
    /// else the reason it isn't.
    private func connect(_ name: String) async -> String? {
        let records = (try? context.fetch(FetchDescriptor<HostRecord>())) ?? []
        guard let record = records.first(where: { $0.name == name }) else {
            let reason = "This host no longer exists."
            setStatus(of: [name], to: .failed(reason))
            return reason
        }
        let shell = shells[name] ?? sessionFor(record)
        shells[name] = shell
        // A session that's already open (the user's terminal, or an earlier command) may have
        // died while the phone slept: prove it before trusting it.
        setStatus(of: [name], to: .connecting)
        if shell.phase == .connected, await shell.checkAlive() {
            setStatus(of: [name], to: .ready)
            return nil
        }
        setStatus(of: [name], to: .connecting)
        connectingShell = shell
        if !shell.isLive {
            await shell.connect(openTerminal: false)
        }
        while shell.isBusy, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
        connectingShell = nil
        let reason: String? = switch shell.phase {
        case .connected: nil
        case .failed(let message), .disconnected(let message): message
        default: "Couldn't connect."
        }
        setStatus(of: [name], to: reason.map { Task.isCancelled ? .pending : .failed($0) } ?? .ready)
        return reason
    }

    private func waitIfPaused() async {
        while snapshot.phase == .paused, !Task.isCancelled {
            await withCheckedContinuation { pauseWaiters.append($0) }
        }
    }

    // MARK: Tools

    fileprivate func updatePlan(_ steps: [UpdatePlanTool.Step]) async -> String {
        await waitIfPaused()
        var remaining = snapshot.plan
        snapshot.plan = steps.compactMap { step in
            let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            // Keep a step's identity when its title stays, so its commands stay under it.
            let existing = remaining.firstIndex { $0.title.caseInsensitiveCompare(title) == .orderedSame }
                .map { remaining.remove(at: $0) }
            return TaskPlanItem(id: existing?.id ?? UUID(), title: title, status: step.status.planStatus)
        }
        return Prompt.updatePlanResult.text()
    }

    fileprivate func connectTool(_ requested: [String]) async -> String {
        await waitIfPaused()
        guard snapshot.isActive, !Task.isCancelled else { return Prompt.runCommandRejected.text() }
        let names = requested.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var lines: [String] = []
        var unknown: [String] = []
        for name in names {
            if let host = snapshot.hosts.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                let reason = await connect(host.name)
                lines.append(reason.map { Prompt.connectFailed.text(host.name, $0) } ?? Prompt.connectConnected.text(host.name))
            } else if let host = eligibleHosts.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                // A host outside the task: the user checks hosts themselves when the setting says so.
                guard !settings.confirmTaskHosts else {
                    lines.append(Prompt.connectNeedsUser.text(host.name))
                    continue
                }
                snapshot.hosts.append(host)
                let reason = await connect(host.name)
                lines.append(reason.map { Prompt.connectFailed.text(host.name, $0) } ?? Prompt.connectConnected.text(host.name))
            } else {
                unknown.append(name)
            }
        }
        if !unknown.isEmpty {
            lines.append(Prompt.connectUnknown.text(unknown.joined(separator: ", "), eligibleHosts.map(\.name).joined(separator: ", ")))
        }
        return lines.joined(separator: "\n")
    }

    fileprivate func runCommand(_ raw: String, purpose: String, hosts requested: [String]?, timeoutSeconds: Int?) async -> String {
        await waitIfPaused()
        guard snapshot.isActive, !Task.isCancelled else { return Prompt.runCommandRejected.text() }
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return Prompt.runCommandNoCommand.text() }
        let timeLimit = AIBackend.timeLimit(timeoutSeconds)

        // Which hosts: the ones asked for, else all of the task's hosts.
        let names = (requested ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var targets = snapshot.hosts
        if !names.isEmpty {
            let unknown = names.filter { name in !snapshot.hosts.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
            guard unknown.isEmpty else {
                return Prompt.runTaskCommandUnknownHosts.text(unknown.joined(separator: ", "), snapshot.hosts.map(\.name).joined(separator: ", "))
            }
            targets = snapshot.hosts.filter { host in names.contains { $0.caseInsensitiveCompare(host.name) == .orderedSame } }
        }
        // A connection that died since the last command (say, while the phone was locked) is
        // reopened before anything runs, so nothing was cut off.
        for host in targets where host.isReady {
            if let shell = shells[host.name], shell.phase != .connected || !shell.connectionIsActive {
                _ = await connect(host.name)
            }
        }
        targets = targets.compactMap { target in snapshot.hosts.first { $0.name == target.name } }
        let unreachable = targets.filter { !$0.isReady }
        targets = targets.filter(\.isReady)
        guard !targets.isEmpty else { return Prompt.runTaskCommandNoHosts.text() }

        var autoRun = settings.autoRunReadOnly && CommandSafety.isReadOnly(command)
        let biometrics = settings.biometricsForSudo && CommandSafety.needsBiometrics(command)
        let askModel = !autoRun && settings.autoRunReadOnly && settings.modelSafetyCheck
            && AIBackend.hasClaude(settings) && AIBackend.mayAskSafetyModel(command)
        let commandID = UUID()
        snapshot.commands.append(TaskCommand(
            id: commandID,
            planItemID: snapshot.plan.last(where: { $0.status == .inProgress })?.id,
            command: command,
            purpose: purpose,
            hosts: targets.map(\.name),
            timeLimit: timeLimit,
            needsBiometrics: biometrics,
            state: autoRun ? .running : askModel ? .checking : .awaitingApproval,
            approval: autoRun ? .readOnly : nil
        ))
        func update(_ change: (inout TaskCommand) -> Void) {
            if let index = snapshot.commands.firstIndex(where: { $0.id == commandID }) { change(&snapshot.commands[index]) }
        }

        let prodTargets = targets.filter(\.isProd)
        if !prodTargets.isEmpty && !settings.agentOnProd {
            update { $0.state = .blocked("Not run: Tern doesn't run commands on production hosts. You can allow it in Keys → AI.") }
            return Prompt.runTaskCommandProdBlocked.text(prodTargets.map(\.name).joined(separator: ", "))
        }

        var checkReason: String?
        if askModel {
            let earlier = snapshot.commands.compactMap { other -> String? in
                guard other.id != commandID else { return nil }
                let on = other.hosts.joined(separator: ", ")
                switch other.state {
                case .finished: return "ran on \(on): \(other.command)"
                case .rejected: return "the user rejected: \(other.command)"
                default: return nil
                }
            }
            let verdict = await safety.verdict(for: SafetyChecker.Request(
                os: targets.map { "\($0.name): \($0.os)" }.joined(separator: "; "),
                isProd: !prodTargets.isEmpty,
                userMessages: [snapshot.prompt],
                earlierCommands: earlier,
                purpose: purpose,
                command: command
            ))
            guard snapshot.isActive else { return Prompt.runCommandRejected.text() }
            if let verdict {
                let name = settings.model(for: .safetyCheck).shortName
                switch verdict.verdict {
                case .allow:
                    autoRun = true
                    update {
                        $0.safetyNote = "Approved by \(name): \(verdict.reason)"
                        $0.safetyApproved = true
                        $0.approval = .safetyCheck
                    }
                case .deny:
                    checkReason = verdict.reason
                    update { $0.safetyNote = "Needs your OK: \(verdict.reason)" }
                }
            }
            update { $0.state = autoRun ? .running : .awaitingApproval }
        }

        if !autoRun {
            let approved = await withTaskCancellationHandler {
                await withCheckedContinuation { decisions[commandID] = $0 }
            } onCancel: {
                Task { @MainActor in self.decide(commandID, run: false) }
            }
            guard approved, snapshot.isActive else {
                update { $0.state = .rejected }
                return checkReason.map { Prompt.runCommandRejectedAfterCheck.text($0) } ?? Prompt.runCommandRejected.text()
            }
            update { $0.approval = .user }
        }
        // Face ID still guards sudo and deletes, also when the safety check approved them.
        if biometrics {
            let hostList = targets.count == 1 ? targets[0].name : "\(targets.count) hosts"
            let ok = (try? await LAContext().evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Run \u{201C}\(command)\u{201D} on \(hostList)"
            )) ?? false
            guard ok else {
                update { $0.state = .failed("Not run: Face ID didn't confirm.") }
                return Prompt.runCommandFaceIDDeclined.text()
            }
        }

        update {
            $0.state = .running
            $0.results = targets.map { TaskHostResult(host: $0.name) }
        }
        setStatus(of: targets.map(\.name), to: .running)
        // Run on every host at once; each result shows as soon as it arrives.
        let perHostLimit = max(3_000, 24_000 / targets.count)
        let runs = targets.map { target in
            Task { () -> String in
                let report: String
                var result = TaskHostResult(host: target.name, isRunning: false)
                if let shell = shells[target.name] {
                    do {
                        let exec = try await shell.exec(command, timeLimit: timeLimit)
                        result.exitStatus = exec.exitStatus
                        result.timedOut = exec.timedOut
                        result.output = String(exec.output.suffix(20_000))
                        if exec.exitStatus == nil, !exec.timedOut, shell.phase != .connected || !shell.connectionIsActive {
                            // The channel ended without a status because the connection went away.
                            result.error = "The connection dropped while it ran."
                            report = Prompt.runTaskCommandConnectionLost.text("no exit status")
                        } else {
                            report = AIBackend.report(exec, timeLimit: timeLimit, redact: settings.redactSecrets, limit: perHostLimit)
                        }
                    } catch {
                        let message = error.localizedDescription
                        result.error = message
                        if shell.phase != .connected || !shell.connectionIsActive {
                            result.error = "The connection dropped: \(message)"
                            report = Prompt.runTaskCommandConnectionLost.text(message)
                        } else {
                            report = Prompt.runCommandCouldNotRun.text(message)
                        }
                    }
                } else {
                    result.error = "Not connected."
                    report = Prompt.runTaskCommandNotConnected.text("no session")
                }
                update { command in
                    if let index = command.results.firstIndex(where: { $0.host == target.name }) { command.results[index] = result }
                }
                let alive = shells[target.name].map { $0.phase == .connected && $0.connectionIsActive } ?? false
                setStatus(of: [target.name], to: alive ? .ready : .failed("The connection dropped."))
                return Prompt.runTaskCommandHostResult.text(target.name, report)
            }
        }
        var reports: [String] = []
        for run in runs { reports.append(await run.value) }
        for host in unreachable {
            let reason: String = if case .failed(let message) = host.status { message } else { "not connected" }
            reports.append(Prompt.runTaskCommandHostResult.text(host.name, Prompt.runTaskCommandNotConnected.text(reason)))
        }
        update { $0.state = .finished }
        try? context.save()
        return reports.joined(separator: "\n\n")
    }

    private func setStatus(of names: [String], to status: TaskHost.Status) {
        for index in snapshot.hosts.indices where names.contains(snapshot.hosts[index].name) {
            snapshot.hosts[index].status = status
        }
    }
}

// MARK: - Tools

/// Lets tools, which run off the main actor, reach the runner without keeping it alive.
nonisolated final class TaskBridge: @unchecked Sendable {
    @MainActor private weak var runner: TaskRunner?

    @MainActor init(_ runner: TaskRunner) {
        self.runner = runner
    }

    @MainActor func updatePlan(_ steps: [UpdatePlanTool.Step]) async -> String {
        await runner?.updatePlan(steps) ?? Prompt.runCommandRejected.text()
    }

    @MainActor func connect(_ hosts: [String]) async -> String {
        await runner?.connectTool(hosts) ?? Prompt.runCommandRejected.text()
    }

    @MainActor func runCommand(_ command: String, purpose: String, hosts: [String]?, timeoutSeconds: Int?) async -> String {
        await runner?.runCommand(command, purpose: purpose, hosts: hosts, timeoutSeconds: timeoutSeconds) ?? Prompt.runCommandRejected.text()
    }
}

@Generable
nonisolated struct TaskSetup {
    @Guide(description: Prompt.guideTaskSetupTitle.text())
    var title: String
    @Guide(description: Prompt.guideTaskSetupHosts.text())
    var hosts: [String]
}

nonisolated struct UpdatePlanTool: Tool {
    let name = "update_plan"
    let description = Prompt.toolUpdatePlanDescription.text()

    @Generable
    nonisolated enum Status {
        case pending
        case inProgress
        case done
        case skipped

        var planStatus: TaskPlanItem.Status {
            switch self {
            case .pending: .pending
            case .inProgress: .inProgress
            case .done: .done
            case .skipped: .skipped
            }
        }
    }

    @Generable
    nonisolated struct Step {
        @Guide(description: Prompt.guidePlanStepTitle.text())
        var title: String
        @Guide(description: Prompt.guidePlanStepStatus.text())
        var status: Status
    }

    @Generable
    nonisolated struct Arguments {
        @Guide(description: Prompt.guideUpdatePlanSteps.text())
        var steps: [Step]
    }

    let bridge: TaskBridge

    @concurrent func call(arguments: Arguments) async throws -> String {
        await bridge.updatePlan(arguments.steps)
    }
}

nonisolated struct ConnectTool: Tool {
    let name = "connect"
    let description = Prompt.toolConnectDescription.text()

    @Generable
    nonisolated struct Arguments {
        @Guide(description: Prompt.guideConnectHosts.text())
        var hosts: [String]
    }

    let bridge: TaskBridge

    @concurrent func call(arguments: Arguments) async throws -> String {
        await bridge.connect(arguments.hosts)
    }
}

nonisolated struct RunTaskCommandTool: Tool {
    let name = "run_command"
    let description = Prompt.toolRunTaskCommandDescription.text()

    @Generable
    nonisolated struct Arguments {
        @Guide(description: Prompt.guideRunCommandCommand.text())
        var command: String
        @Guide(description: Prompt.guideRunCommandPurpose.text())
        var purpose: String
        @Guide(description: Prompt.guideRunTaskCommandHosts.text())
        var hosts: [String]?
        @Guide(description: Prompt.guideRunCommandTimeoutSeconds.text())
        var timeoutSeconds: Int?
    }

    let bridge: TaskBridge

    @concurrent func call(arguments: Arguments) async throws -> String {
        await bridge.runCommand(arguments.command, purpose: arguments.purpose, hosts: arguments.hosts, timeoutSeconds: arguments.timeoutSeconds)
    }
}
