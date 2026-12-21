import SwiftData
import SwiftUI

/// The Tasks tab: start a task, and see running and earlier ones.
struct TasksView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \TaskRecord.createdAt, order: .reverse) private var records: [TaskRecord]
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.taskPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Tasks")
                        .font(.system(size: 32, weight: .bold))
                        .tracking(-0.64)
                        .foregroundStyle(Theme.text)
                        .padding(.bottom, 6)
                    newTaskField
                    Text("Describe what to do. Tern picks the hosts, plans the steps and asks before it changes anything.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textMuted)

                    let active = records.filter(\.isActive)
                    let earlier = records.filter { !$0.isActive }
                    if records.isEmpty {
                        emptyState.padding(.top, 8)
                    }
                    if !active.isEmpty {
                        SectionLabel("Running").padding(.top, 8)
                        ForEach(active) { TaskRow(record: $0) }
                    }
                    if !earlier.isEmpty {
                        SectionLabel("Earlier").padding(.top, 8)
                        ForEach(earlier) { TaskRow(record: $0) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .hideNavigationBar()
            .navigationDestination(for: UUID.self) { id in
                TaskDetailView(taskID: id)
            }
        }
    }

    private var newTaskField: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Image(systemName: "sparkle")
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 3)
            TextField("", text: $draft, prompt: Text("\u{201C}free up space on the web boxes\u{201D}").foregroundStyle(Theme.textMuted), axis: .vertical)
                .lineLimit(1...4)
                .font(.system(size: 15))
                .foregroundStyle(Theme.text)
                .focused($fieldFocused)
                .submitLabel(.go)
                .onChange(of: draft) {
                    // Return starts the task; the field is multi-line only so long tasks wrap.
                    if draft.contains("\n") {
                        draft = draft.replacingOccurrences(of: "\n", with: "")
                        start()
                    }
                }
            if !trimmedDraft.isEmpty {
                Button(action: start) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Theme.accent))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start task")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .card(stroke: fieldFocused ? Theme.accent.opacity(0.6) : Theme.border)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No tasks yet")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("Try \u{201C}check disk space on all hosts\u{201D} or \u{201C}restart nginx on web-01 and show its status\u{201D}.")
                .font(.system(size: 14))
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card(dashed: true)
    }

    private func start() {
        let text = trimmedDraft
        guard !text.isEmpty else { return }
        draft = ""
        fieldFocused = false
        model.startTask(text)
    }
}

private struct TaskRow: View {
    @Environment(AppModel.self) private var model
    let record: TaskRecord

    var body: some View {
        Button {
            model.taskPath.append(record.taskID)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text(record.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 8) {
                    TaskStatusPill(status: record.status)
                    if !record.hostNames.isEmpty {
                        Text(hostSummary)
                            .font(.mono(11.5))
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(record.createdAt, format: .relative(presentation: .named))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(record.isActive ? "Stop and delete" : "Delete", systemImage: "trash", role: .destructive) {
                model.deleteTask(record)
            }
        }
    }

    private var hostSummary: String {
        record.hostNames.count <= 3
            ? record.hostNames.joined(separator: ", ")
            : record.hostNames.prefix(2).joined(separator: ", ") + " +\(record.hostNames.count - 2)"
    }
}

struct TaskStatusPill: View {
    let status: String

    var body: some View {
        Text(status)
            .font(.system(size: 11, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(background))
    }

    private var foreground: Color {
        switch status {
        case "done": Theme.successSoft
        case "failed": Theme.dangerSoft
        case "stopped", "paused": Theme.textSecondary
        default: Theme.accent
        }
    }

    private var background: Color {
        switch status {
        case "done": Theme.successBG
        case "failed": Theme.dangerBG
        case "stopped", "paused": Theme.surfaceRaised
        default: Theme.warnBG
        }
    }
}

#Preview {
    TasksView()
        .previewEnvironment()
}
