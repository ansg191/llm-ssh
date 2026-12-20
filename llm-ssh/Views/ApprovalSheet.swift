import SwiftUI

/// Review sheet for commands the AI wants to run. Biometric approval is simulated.
struct ApprovalSheet: View {
    let change: ProposedChange
    var onApprove: ([String]) -> Void
    var onReject: () -> Void

    @State private var commands: [String]
    @State private var isEditing = false
    @State private var isAuthorizing = false

    init(change: ProposedChange, onApprove: @escaping ([String]) -> Void, onReject: @escaping () -> Void) {
        self.change = change
        self.onApprove = onApprove
        self.onReject = onReject
        _commands = State(initialValue: change.commands)
    }

    #if os(macOS)
    private let biometryName = "Touch ID"
    private let biometryIcon = "touchid"
    #else
    private let biometryName = "Face ID"
    private let biometryIcon = "faceid"
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    Text(change.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(Theme.text)
                    Spacer(minLength: 0)
                    RiskBadge(risk: change.risk)
                }
                Text(change.summary)
                    .font(.system(size: 13.5))
                    .lineSpacing(2)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.top, -6)

                if let diff = change.diff {
                    DiffView(diff: diff)
                }

                VStack(spacing: 8) {
                    ForEach(commands.indices, id: \.self) { index in
                        CommandRow(index: index + 1, text: $commands[index], isEditing: isEditing)
                    }
                }

                HStack(spacing: 8) {
                    ForEach(change.stats) { stat in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(stat.label).foregroundStyle(Theme.textMuted)
                            Text(stat.value)
                                .fontWeight(.semibold)
                                .foregroundStyle(color(for: stat.tone))
                        }
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.stat))
                    }
                }

                VStack(spacing: 10) {
                    Button {
                        authorize()
                    } label: {
                        HStack(spacing: 8) {
                            if isAuthorizing {
                                ProgressView().controlSize(.small).tint(Theme.onAccent)
                                Text("Checking \(biometryName)…")
                            } else {
                                Image(systemName: biometryIcon)
                                Text("Approve with \(biometryName)")
                            }
                        }
                        .font(.system(size: 16, weight: .semibold))
                    }
                    .buttonStyle(.tern(.primary, height: 52, radius: 14))
                    .disabled(isAuthorizing)

                    HStack(spacing: 10) {
                        Button(isEditing ? "Done" : "Edit") { isEditing.toggle() }
                            .buttonStyle(.tern(.muted, height: 46, radius: 14))
                        Button("Reject") { onReject() }
                            .buttonStyle(.tern(.reject, height: 46, radius: 14))
                    }
                    .disabled(isAuthorizing)
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 18)
            .padding(.top, 28)
            .padding(.bottom, 24)
        }
        .background(Theme.sheet)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.sheet)
        .presentationCornerRadius(24)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 620)
        #endif
    }

    private func authorize() {
        isAuthorizing = true
        Task {
            try? await Task.sleep(for: .milliseconds(900))
            onApprove(commands.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        }
    }

    private func color(for tone: ImpactStat.Tone) -> Color {
        switch tone {
        case .neutral: Theme.text
        case .good: Theme.success
        case .bad: Theme.danger
        }
    }
}

struct RiskBadge: View {
    let risk: RiskLevel

    var body: some View {
        Text(risk.rawValue)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(background))
            .fixedSize()
    }

    private var foreground: Color {
        switch risk {
        case .low: Theme.success
        case .medium: Theme.accent
        case .high: Theme.danger
        }
    }

    private var background: Color {
        switch risk {
        case .low: Theme.successBG
        case .medium: Theme.warnBG
        case .high: Theme.dangerBG
        }
    }
}

struct DiffView: View {
    let diff: FileDiff

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(diff.file).font(.mono(12))
                Spacer()
                Text(diff.summary).font(.system(size: 12))
            }
            .foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            Rectangle().fill(Theme.divider).frame(height: 1)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(diff.lines) { line in
                    Text("\(line.number) \(sign(line.kind)) \(line.text)")
                        .font(.mono(12))
                        .lineSpacing(3)
                        .foregroundStyle(foreground(line.kind))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 1.5)
                        .background(background(line.kind))
                }
            }
            .padding(.vertical, 6)
        }
        .card(radius: 14, fill: Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func sign(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .context: " "
        case .removed: "−"
        case .added: "+"
        }
    }

    private func foreground(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .context: Theme.textMuted
        case .removed: Theme.dangerSoft
        case .added: Theme.successSoft
        }
    }

    private func background(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .context: .clear
        case .removed: Theme.dangerBG
        case .added: Theme.successBG
        }
    }
}

struct CommandRow: View {
    let index: Int
    @Binding var text: String
    let isEditing: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(index)")
                .font(.mono(12, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
            if isEditing {
                TextField("Command", text: $text, axis: .vertical)
                    .font(.mono(12.5))
                    .foregroundStyle(Theme.text)
                    .plainTextInput()
            } else {
                Text(text)
                    .font(.mono(12.5))
                    .lineSpacing(2)
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .card(radius: 12, fill: Theme.background, stroke: isEditing ? Theme.accent : Theme.border)
    }
}

#Preview {
    ApprovalSheet(change: MockData.nginxFix(origin: .agent), onApprove: { _ in }, onReject: {})
}
