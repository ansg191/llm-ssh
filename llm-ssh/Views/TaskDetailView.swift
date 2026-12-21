import SwiftData
import SwiftUI

/// One task: live while it runs in this launch, otherwise as it was stored.
struct TaskDetailView: View {
    let taskID: UUID
    @Environment(AppModel.self) private var model
    @Query private var records: [TaskRecord]

    init(taskID: UUID) {
        self.taskID = taskID
        _records = Query(filter: #Predicate<TaskRecord> { $0.taskID == taskID })
    }

    var body: some View {
        if let runner = model.runner(for: taskID) {
            TaskScreen(snapshot: runner.snapshot, runner: runner, record: records.first)
        } else if let record = records.first, let snapshot = record.snapshot {
            TaskScreen(snapshot: snapshot, runner: nil, record: record)
        } else {
            ContentUnavailableView("Task deleted", systemImage: "trash")
                .background(Theme.background)
        }
    }
}

private struct TaskScreen: View {
    let snapshot: TaskSnapshot
    let runner: TaskRunner?
    let record: TaskRecord?
    @Environment(AppModel.self) private var model
    @State private var confirmStop = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                Rectangle().fill(Theme.divider).frame(height: 1)
                VStack(alignment: .leading, spacing: 14) {
                    banner
                    timeline
                    if let summary = snapshot.summary, !summary.isEmpty {
                        summaryCard(summary)
                    }
                }                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(Theme.background, for: .navigationBar)
        #endif
        .toolbar {
            if let record {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(snapshot.isActive ? "Stop and delete" : "Delete task", systemImage: "trash", role: .destructive) {
                            model.deleteTask(record)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
        }
        .sheet(item: hostKeyPrompt, onDismiss: {
            runner?.connectingShell?.answerHostKeyPrompt(trust: false)
        }) { prompt in
            HostKeyPromptView(prompt: prompt) { trust in
                runner?.connectingShell?.answerHostKeyPrompt(trust: trust)
            }
        }
        .confirmationDialog("Stop this task?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop task", role: .destructive) { runner?.stop() }
        } message: {
            Text("Commands that already ran stay done. Nothing else will run.")
        }
    }

    private var hostKeyPrompt: Binding<HostKeyPrompt?> {
        Binding(
            get: { runner?.connectingShell?.hostKeyPrompt },
            set: { _ in }
        )
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Task · \(snapshot.statusLabel)")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.96)
                    .textCase(.uppercase)
                    .foregroundStyle(stateColor)
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let end = snapshot.endedAt ?? context.date
                    Text(Duration.seconds(max(0, end.timeIntervalSince(snapshot.startedAt))).formatted(.time(pattern: .minuteSecond)))
                        .font(.mono(12))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textMuted)
                }
            }
            Text(snapshot.title)
                .font(.system(size: 22, weight: .bold))
                .lineSpacing(2)
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
            if snapshot.title != snapshot.prompt {
                Text(snapshot.prompt)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
            }
            if !snapshot.hosts.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(snapshot.hosts) { TaskHostChip(host: $0) }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 14)
    }

    private var stateColor: Color {
        switch snapshot.phase {
        case .finished: Theme.success
        case .failed: Theme.danger
        case .stopped, .paused: Theme.textMuted
        default: Theme.accent
        }
    }

    // MARK: Banner

    @ViewBuilder
    private var banner: some View {
        switch snapshot.phase {
        case .choosingHosts:
            progress("Picking the hosts…")
        case .confirmingHosts:
            if let runner {
                HostConfirmPanel(runner: runner, picked: snapshot.hosts.map(\.name))
            }
        case .connecting:
            let current = snapshot.hosts.first { $0.status == .connecting }?.name
            progress(current.map { "Connecting to \($0)…" } ?? "Connecting…")
        case .running where snapshot.plan.isEmpty && snapshot.commands.isEmpty:
            progress("Planning…")
        case .paused:
            note("Paused. Nothing new runs until you resume.", icon: "pause.circle", color: Theme.textSecondary)
        case .stopped:
            note("Stopped. Commands that already ran stay done.", icon: "stop.circle", color: Theme.textSecondary)
        case .failed(let message):
            note(message, icon: "exclamationmark.triangle", color: Theme.dangerSoft)
        default:
            EmptyView()
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(Theme.accent)
            Text(text).font(.system(size: 14)).foregroundStyle(Theme.textSecondary)
        }
        .padding(.vertical, 4)
    }

    private func note(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 14))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .card(radius: 12)
    }

    // MARK: Timeline

    @ViewBuilder
    private var timeline: some View {
        let planIDs = Set(snapshot.plan.map(\.id))
        let loose = snapshot.commands.filter { command in command.planItemID.map { !planIDs.contains($0) } ?? true }
        ForEach(loose) { command in
            TaskCommandCard(command: command, runner: runner)
        }
        if !snapshot.plan.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(snapshot.plan.enumerated()), id: \.element.id) { index, item in
                    PlanRow(
                        item: item,
                        isLast: index == snapshot.plan.count - 1,
                        isLive: snapshot.isActive,
                        commands: snapshot.commands.filter { $0.planItemID == item.id },
                        runner: runner
                    )
                }
            }
        }
    }

    private func summaryCard(_ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Summary", systemImage: "sparkle")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text(AttributedString.tern(markdown: summary))
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card(radius: 14)
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 10) {
            if snapshot.isActive, let runner {
                Button(snapshot.phase == .paused ? "Resume" : "Pause") { runner.togglePause() }
                    .buttonStyle(.tern(.muted, height: 48, radius: 14))
                    .disabled(snapshot.phase != .running && snapshot.phase != .paused)
                Button("Stop task") { confirmStop = true }
                    .buttonStyle(.tern(.destructive, height: 48, radius: 14))
            } else {
                Button("Run again") { model.startTask(snapshot.prompt) }
                    .buttonStyle(.tern(.muted, height: 48, radius: 14))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Theme.bar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }
}

// MARK: - Hosts

struct TaskHostChip: View {
    let host: TaskHost

    var body: some View {
        HStack(spacing: 4) {
            if host.status == .connecting || host.status == .running {
                ProgressView().controlSize(.mini).tint(Theme.accent)
            }
            Text(label)
        }
        .font(.mono(11.5, weight: .medium))
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(background))
        .help(failure ?? host.address)
    }

    private var failure: String? {
        if case .failed(let message) = host.status { message } else { nil }
    }

    private var label: String {
        switch host.status {
        case .failed: "\(host.name) ✕"
        default: host.isProd ? "\(host.name) · prod" : host.name
        }
    }

    private var foreground: Color {
        switch host.status {
        case .ready: Theme.successSoft
        case .connecting, .running: Theme.accent
        case .failed: Theme.dangerSoft
        case .pending: Theme.textMuted
        }
    }

    private var background: Color {
        switch host.status {
        case .ready: Theme.successBG
        case .connecting, .running: Theme.warnBG
        case .failed: Theme.dangerBG
        case .pending: Theme.surfaceRaised
        }
    }
}

/// Shown when the hosts setting asks for a check, or when Claude couldn't tell which hosts.
private struct HostConfirmPanel: View {
    let runner: TaskRunner
    let picked: [String]
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(picked.isEmpty ? "Tern couldn't tell which hosts you mean. Pick them:" : "Tern picked these hosts. Check them before it starts.")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(runner.eligibleHosts) { host in
                    Button {
                        if selected.contains(host.name) { selected.remove(host.name) } else { selected.insert(host.name) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: selected.contains(host.name) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(host.name) ? Theme.accent : Theme.textMuted)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.name).font(.mono(13.5, weight: .medium)).foregroundStyle(Theme.text)
                                Text([host.os, host.group, host.isProd ? "prod" : nil].compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textMuted)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 10) {
                Button("Cancel") { runner.confirmHosts([]) }
                    .buttonStyle(.tern(.secondary, radius: 10))
                Button(selected.count == 1 ? "Start on 1 host" : "Start on \(selected.count) hosts") {
                    runner.confirmHosts(runner.eligibleHosts.map(\.name).filter(selected.contains))
                }
                .buttonStyle(.tern(.primary, radius: 10))
                .disabled(selected.isEmpty)
            }
        }
        .padding(14)
        .card(radius: 14, stroke: Theme.warnBorder)
        .onAppear { selected = Set(picked) }
    }
}

// MARK: - Plan

private struct PlanRow: View {
    let item: TaskPlanItem
    let isLast: Bool
    let isLive: Bool
    let commands: [TaskCommand]
    let runner: TaskRunner?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                marker
                if !isLast {
                    Rectangle().fill(Theme.divider).frame(width: 2).frame(maxHeight: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(item.title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(item.status == .pending || item.status == .skipped ? Theme.textMuted : Theme.text)
                    .strikethrough(item.status == .skipped, color: Theme.textMuted)
                    .padding(.top, 2)
                ForEach(commands) { command in
                    TaskCommandCard(command: command, runner: runner)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 18)
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.default, value: item.status)
    }

    @ViewBuilder
    private var marker: some View {
        switch item.status {
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.success)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.successBG))
        case .inProgress where isLive:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.accent)
                .frame(width: 22, height: 22)
                .overlay(Circle().strokeBorder(Theme.accent, lineWidth: 2))
        case .inProgress:
            Circle()
                .strokeBorder(Theme.accent, lineWidth: 2)
                .frame(width: 22, height: 22)
        case .pending:
            Circle()
                .strokeBorder(Theme.border, lineWidth: 2)
                .frame(width: 22, height: 22)
        case .skipped:
            Image(systemName: "minus")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.textMuted)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.surfaceRaised))
        }
    }
}

// MARK: - Commands

private struct TaskCommandCard: View {
    let command: TaskCommand
    let runner: TaskRunner?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if command.needsBiometrics, command.state == .awaitingApproval {
                    Label("Face ID", systemImage: "faceid")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .foregroundStyle(tint)
            if !command.purpose.isEmpty {
                Text(command.purpose)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = command.safetyNote {
                Label(note, systemImage: command.safetyApproved ? "checkmark.shield" : "hand.raised")
                    .font(.system(size: 13))
                    .foregroundStyle(command.safetyApproved ? Theme.success : Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("$ " + command.command)
                .font(.mono(12.5))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.background))
            Text(details)
                .font(.system(size: 11.5))
                .foregroundStyle(command.timeLimit == 0 ? Theme.accent : Theme.textMuted)

            switch command.state {
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                    Text("Checking it against what you asked…").font(.system(size: 13)).foregroundStyle(Theme.textMuted)
                }
            case .awaitingApproval:
                if let runner {
                    HStack(spacing: 10) {
                        Button("Skip") { runner.decide(command.id, run: false) }
                            .buttonStyle(.tern(.secondary, height: 40, radius: 10))
                        Button(command.hosts.count == 1 ? "Run" : "Run on \(command.hosts.count) hosts") {
                            runner.decide(command.id, run: true)
                        }
                        .buttonStyle(.tern(.primary, height: 40, radius: 10))
                    }
                }
            case .blocked(let message), .failed(let message):
                Text(message).font(.system(size: 13)).foregroundStyle(Theme.dangerSoft)
            default:
                EmptyView()
            }

            if !command.results.isEmpty {
                VStack(spacing: 6) {
                    ForEach(command.results) { result in
                        HostResultRow(result: result, startExpanded: command.results.count == 1)
                    }
                }
            }
        }
        .padding(12)
        .card(radius: 12, stroke: command.state == .awaitingApproval ? Theme.warnBorder : Theme.border)
    }

    private var details: String {
        let on = command.hosts.count <= 3 ? command.hosts.joined(separator: ", ") : "\(command.hosts.count) hosts"
        let limit = command.timeLimit == 0 ? "no time limit" : "time limit \(CommandCard.formatLimit(command.timeLimit))"
        return "On \(on) · \(limit)"
    }

    private var title: String {
        switch command.state {
        case .checking: "Safety check"
        case .awaitingApproval: "Needs your OK"
        case .running: command.results.isEmpty ? "Starting" : "Running"
        case .finished:
            switch command.approval {
            case .readOnly: "Read-only · ran automatically"
            case .safetyCheck: "Ran · approved by the safety check"
            case .user, nil: "Ran · you approved"
            }
        case .rejected: "Skipped"
        case .blocked: "Blocked"
        case .failed: "Not run"
        }
    }

    private var icon: String {
        switch command.state {
        case .checking: "shield"
        case .awaitingApproval: "hand.raised"
        case .running: "play.circle"
        case .finished: command.results.allSatisfy(\.succeeded) ? "checkmark.circle" : "exclamationmark.circle"
        case .rejected: "forward"
        case .blocked, .failed: "xmark.octagon"
        }
    }

    private var tint: Color {
        switch command.state {
        case .checking, .awaitingApproval, .running: Theme.accent
        case .finished: command.results.allSatisfy(\.succeeded) ? Theme.success : Theme.accent
        case .rejected: Theme.textMuted
        case .blocked, .failed: Theme.danger
        }
    }
}

private struct HostResultRow: View {
    let result: TaskHostResult
    let startExpanded: Bool
    @State private var expanded: Bool?

    private var isExpanded: Bool { expanded ?? startExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded = !isExpanded
            } label: {
                HStack(spacing: 8) {
                    statusIcon.frame(width: 16)
                    Text(result.host).font(.mono(12.5, weight: .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Text(statusText).font(.system(size: 12)).foregroundStyle(statusColor)
                    if hasOutput {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasOutput)
            if isExpanded, hasOutput {
                ScrollView(.horizontal) {
                    Text(shownOutput)
                        .font(.mono(11.5))
                        .foregroundStyle(result.error == nil ? Theme.textSecondary : Theme.dangerSoft)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.background))
            }
        }
    }

    private var hasOutput: Bool { !result.isRunning && (!result.output.isEmpty || result.error != nil) }

    private var shownOutput: String {
        if let error = result.error { return error }
        let lines = result.output.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.count > 40 ? ["… \(lines.count - 40) earlier lines"] + lines.suffix(40).map(String.init) : lines.map(String.init)
        return trimmed.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    @ViewBuilder
    private var statusIcon: some View {
        if result.isRunning {
            ProgressView().controlSize(.mini).tint(Theme.accent)
        } else if result.succeeded {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.success)
        } else if result.timedOut {
            Image(systemName: "clock").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.accent)
        } else {
            Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.danger)
        }
    }

    private var statusText: String {
        if result.isRunning { return "running" }
        if result.error != nil { return "couldn't run" }
        if result.timedOut { return "timed out" }
        if let code = result.exitStatus { return code == 0 ? (result.output.isEmpty ? "ok · no output" : "ok") : "exit \(code)" }
        return "no exit status"
    }

    private var statusColor: Color {
        if result.isRunning { return Theme.textMuted }
        return result.succeeded ? Theme.textMuted : Theme.accent
    }
}
