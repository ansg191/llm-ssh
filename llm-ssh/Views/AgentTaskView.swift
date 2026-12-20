import SwiftUI

struct AgentTaskView: View {
    @Environment(AppModel.self) private var model
    @State private var reviewing: ProposedChange?
    @State private var confirmStop = false

    private var task: AgentTask { model.task }
    private var isActive: Bool { task.state == .running || task.state == .paused }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    Rectangle().fill(Theme.divider).frame(height: 1)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(task.steps.enumerated()), id: \.element.id) { index, step in
                            StepRow(
                                step: step,
                                isLast: index == task.steps.count - 1,
                                canAct: task.state == .running,
                                onReview: { reviewing = step.change },
                                onSkip: { model.skipPendingStep(reason: "Skipped by you") }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                }
            }
            .background(Theme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) { controls }
            .hideNavigationBar()
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    model.tickClock()
                }
            }
            .sheet(item: $reviewing) { change in
                ApprovalSheet(change: change) { _ in
                    reviewing = nil
                    model.approvePendingStep()
                } onReject: {
                    reviewing = nil
                    model.skipPendingStep(reason: "Rejected by you")
                }
            }
            .confirmationDialog("Stop this task?", isPresented: $confirmStop, titleVisibility: .visible) {
                Button("Stop task", role: .destructive) { model.stopTask() }
            } message: {
                Text("Steps that already ran stay done. Nothing else will run.")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Task · \(stateLabel)")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.96)
                    .textCase(.uppercase)
                    .foregroundStyle(stateColor)
                Spacer()
                Text(Duration.seconds(task.elapsed).formatted(.time(pattern: .minuteSecond)))
                    .font(.mono(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textMuted)
            }
            Text(task.title)
                .font(.system(size: 22, weight: .bold))
                .lineSpacing(2)
                .foregroundStyle(Theme.text)
            FlowLayout(spacing: 6) {
                ForEach(task.hosts) { host in
                    HostChip(host: host)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 14)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if isActive {
                Button(task.state == .paused ? "Resume" : "Pause") { model.togglePause() }
                    .buttonStyle(.tern(.muted, height: 48, radius: 14))
                Button("Stop task") { confirmStop = true }
                    .buttonStyle(.tern(.destructive, height: 48, radius: 14))
            } else {
                Button("Run the demo task again") { model.resetTask() }
                    .buttonStyle(.tern(.muted, height: 48, radius: 14))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Theme.bar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private var stateLabel: String {
        switch task.state {
        case .running: "running"
        case .paused: "paused"
        case .stopped: "stopped"
        case .finished: "done"
        }
    }

    private var stateColor: Color {
        switch task.state {
        case .running: Theme.accent
        case .paused: Theme.textMuted
        case .stopped: Theme.danger
        case .finished: Theme.success
        }
    }
}

struct HostChip: View {
    let host: HostProgress

    var body: some View {
        Text(label)
            .font(.mono(11.5, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(background))
    }

    private var label: String {
        switch host.state {
        case .done: "\(host.name) ✓"
        case .waiting: "\(host.name) waiting"
        case .running: "\(host.name) running"
        case .pending: host.name
        }
    }

    private var foreground: Color {
        switch host.state {
        case .done: Theme.successSoft
        case .waiting, .running: Theme.accent
        case .pending: Theme.textMuted
        }
    }

    private var background: Color {
        switch host.state {
        case .done: Theme.successBG
        case .waiting, .running: Theme.warnBG
        case .pending: Theme.surfaceRaised
        }
    }
}

struct StepRow: View {
    let step: AgentStep
    let isLast: Bool
    let canAct: Bool
    var onReview: () -> Void
    var onSkip: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                marker
                if !isLast {
                    Rectangle().fill(Theme.divider).frame(width: 2).frame(maxHeight: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: step.state == .needsApproval ? 8 : 4) {
                Text(step.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(step.state == .pending || step.state == .skipped ? Theme.textMuted : Theme.text)
                    .strikethrough(step.state == .skipped, color: Theme.textMuted)
                if step.state == .needsApproval, let change = step.change {
                    approvalBox(change)
                } else {
                    if let command = step.command {
                        Text(command).font(.mono(11.5)).foregroundStyle(Theme.textMuted)
                    }
                    if let detail = step.detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(step.detailIsSuccess ? Theme.success : Theme.textMuted)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 16)
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.default, value: step.state)
    }

    private func approvalBox(_ change: ProposedChange) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(change.commands, id: \.self) { command in
                Text(command)
                    .font(.mono(11.5))
                    .lineSpacing(2)
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = step.detail {
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
            HStack(spacing: 8) {
                Button("Review", action: onReview)
                    .buttonStyle(.tern(.primary, radius: 10))
                Button("Skip", action: onSkip)
                    .buttonStyle(.tern(.secondary, radius: 10))
            }
            .disabled(!canAct)
        }
        .padding(10)
        .card(radius: 12, stroke: Theme.warnBorder)
    }

    @ViewBuilder
    private var marker: some View {
        switch step.state {
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.success)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.successBG))
        case .needsApproval:
            Text("!")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accent))
        case .running:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.accent)
                .frame(width: 22, height: 22)
                .overlay(Circle().strokeBorder(Theme.accent, lineWidth: 2))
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

#Preview {
    AgentTaskView()
        .environment(AppModel())
        .preferredColorScheme(.dark)
}
