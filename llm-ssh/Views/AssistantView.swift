import SwiftUI

/// The AI assistant for a session, shown as a sheet over the live terminal.
struct AssistantView: View {
    @Bindable var assistant: AssistantSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var inputFocused: Bool
    @State private var detent: PresentationDetent = .large

    private static let suggestions = [
        "What's using the most disk space?",
        "Explain the last error in my terminal",
        "Are any services failing?",
        "Who logged in recently?",
    ]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if assistant.items.isEmpty {
                            emptyState
                        }
                        ForEach(assistant.items) { item in
                            AssistantItemRow(item: item, assistant: assistant) { detent = .medium }
                        }
                        if assistant.isResponding, !isShowingProgress {
                            ThinkingRow()
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: assistant.items.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            .background(Theme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) { inputBar }
            .navigationTitle("Ask Tern")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Ask Tern")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        ModelMenu(assistant: assistant, short: false)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        assistant.reset()
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .disabled(assistant.items.isEmpty)
                    .accessibilityLabel("New conversation")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .preferredColorScheme(.dark)
    }

    /// True while the newest row already shows activity (streaming text, a running command).
    private var isShowingProgress: Bool {
        switch assistant.items.last {
        case .reply: true
        case .command(let proposal): [.checking, .awaitingApproval, .running].contains(proposal.state)
        default: false
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "sparkle")
                .font(.system(size: 26))
                .foregroundStyle(Theme.accent)
            Text("Ask about \(assistant.host.name)")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Theme.text)
            if assistant.plannedModelName == nil {
                Text("Add an Anthropic API key in Keys → AI provider to use Claude, or turn on the on-device fallback.")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Tern can read your terminal and run commands on this server. You approve every command that could change something.")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Self.suggestions, id: \.self) { suggestion in
                        Button(suggestion) { assistant.send(suggestion) }
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .card(radius: 12)
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !assistant.isConnected {
                Label("Not connected: Tern can't run commands until you reconnect.", systemImage: "bolt.horizontal.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textMuted)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask Tern", text: $assistant.draft,
                          prompt: Text("Ask about this server…").foregroundStyle(Theme.textMuted),
                          axis: .vertical)
                    .lineLimit(1...5)
                    .autocorrectionDisabled()
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.text)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit { assistant.send() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .card(radius: 12, stroke: inputFocused ? Theme.accent : Theme.border)

                if assistant.isResponding {
                    Button {
                        assistant.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .frame(width: 44, height: 44)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceRaised))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                } else {
                    Button {
                        assistant.send()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 44, height: 44)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Theme.bar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }
}

/// One row of a conversation, shared by the full sheet and the docked block.
struct AssistantItemRow: View {
    let item: AssistantItem
    let assistant: AssistantSession
    /// Called after a proposed command was typed at the terminal prompt.
    var onTypedInTerminal: () -> Void = {}

    var body: some View {
        switch item {
        case .user(_, let text):
            HStack {
                Spacer(minLength: 48)
                Text(text)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surfaceRaised))
                    .textSelection(.enabled)
            }
        case .reply(_, let text):
            ReplyText(text: text)
        case .readTerminal(_, let lines):
            Label("Read \(lines) lines of your terminal", systemImage: "text.viewfinder")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textMuted)
        case .command(let proposal):
            CommandCard(proposal: proposal) { decision in
                assistant.decide(proposal, decision)
                if decision == .typeInTerminal { onTypedInTerminal() }
            }
        case .notice(_, let text):
            Label(text, systemImage: "exclamationmark.circle")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.dangerSoft)
                .fixedSize(horizontal: false, vertical: true)
        case .info(_, let text):
            Label(text, systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textMuted)
        }
    }
}

/// A model reply: inline markdown for prose, and fenced code blocks shown as-is in a monospaced box.
struct ReplyText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let prose):
                    Text(AttributedString.tern(markdown: prose))
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.text)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.mono(12))
                            .foregroundStyle(Theme.textSecondary)
                            .textSelection(.enabled)
                            .fixedSize()
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
                }
            }
        }
    }

    enum Block { case prose(String), code(String) }

    /// Splits on fence lines. An unclosed fence (mid-stream) runs to the end as code.
    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var current: [Substring] = []
        var inCode = false
        func flush() {
            let joined = current.joined(separator: "\n")
            if inCode {
                blocks.append(.code(joined))
            } else {
                let prose = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                if !prose.isEmpty { blocks.append(.prose(prose)) }
            }
            current = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
            } else {
                current.append(line)
            }
        }
        flush()
        return blocks
    }
}

struct ThinkingRow: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(Theme.accent)
            Text("Thinking…")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textMuted)
        }
    }
}

/// A command the assistant proposed, with approval buttons and, once it ran, its output.
struct CommandCard: View {
    static func formatLimit(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds % 3600 == 0 { return "\(seconds / 3600) h" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds / 60) min \(seconds % 60) s"
    }

    let proposal: CommandProposal
    var onDecide: (CommandProposal.Decision) -> Void
    @State private var expanded = false

    private static let collapsedLines = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(tint)
                Spacer()
                if proposal.needsBiometrics, proposal.state == .awaitingApproval {
                    Label("Face ID", systemImage: "faceid")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textMuted)
                }
            }
            if !proposal.purpose.isEmpty {
                Text(proposal.purpose)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = proposal.safetyNote {
                Label(note, systemImage: proposal.safetyNoteApproved ? "checkmark.shield" : "hand.raised")
                    .font(.system(size: 13))
                    .foregroundStyle(proposal.safetyNoteApproved ? Theme.success : Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(proposal.timeLimit == 0 ? "No time limit" : "Time limit \(Self.formatLimit(proposal.timeLimit))")
                .font(.system(size: 11.5))
                .foregroundStyle(proposal.timeLimit == 0 ? Theme.accent : Theme.textMuted)
            Text("$ " + proposal.command)
                .font(.mono(13))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.background))

            switch proposal.state {
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                    Text("Checking it against what you asked…").font(.system(size: 13)).foregroundStyle(Theme.textMuted)
                }
            case .awaitingApproval:
                HStack(spacing: 10) {
                    Button("Reject") { onDecide(.reject) }
                        .buttonStyle(.tern(.reject, height: 40))
                    Button("Run") { onDecide(.run) }
                        .buttonStyle(.tern(.primary, height: 40))
                }
                Button("Type it in my terminal instead") { onDecide(.typeInTerminal) }
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textMuted)
                    .buttonStyle(.plain)
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                    Text("Running…").font(.system(size: 13)).foregroundStyle(Theme.textMuted)
                }
            case .finished:
                output
            case .blocked(let message), .failed(let message):
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            case .rejected, .typedInTerminal:
                EmptyView()
            }
        }
        .padding(14)
        .card(radius: 14, fill: Theme.surface,
              stroke: proposal.state == .awaitingApproval ? Theme.accent.opacity(0.6) : Theme.border)
    }

    @ViewBuilder
    private var output: some View {
        let lines = proposal.output.split(separator: "\n", omittingEmptySubsequences: false)
        let long = lines.count > Self.collapsedLines
        if proposal.output.isEmpty {
            Text("(no output)").font(.mono(12)).foregroundStyle(Theme.textMuted)
        } else {
            Text(expanded || !long ? proposal.output : lines.prefix(Self.collapsedLines).joined(separator: "\n"))
                .font(.mono(12))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button(expanded ? "Show less" : "Show all \(lines.count) lines") { expanded.toggle() }
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
        }
    }

    private var title: String {
        switch proposal.state {
        case .checking: "Safety check"
        case .awaitingApproval: "Wants to run"
        case .running: proposal.safetyNoteApproved ? "Running · approved" : proposal.autoApproved ? "Running (read-only)" : "Running"
        case .finished(let status, let timedOut):
            if timedOut { "Stopped waiting: time limit" }
            else if let status { status == 0 ? "Ran · exit 0" : "Ran · exit \(status)" }
            else { "Ran · no exit status" }
        case .rejected: "Rejected · not run"
        case .typedInTerminal: "Typed in your terminal"
        case .blocked: "Not run"
        case .failed: "Failed"
        }
    }

    private var icon: String {
        switch proposal.state {
        case .checking: "shield"
        case .awaitingApproval: "terminal"
        case .running: "hourglass"
        case .finished(let status, let timedOut): (status == 0 && !timedOut) ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        case .rejected: "xmark.circle"
        case .typedInTerminal: "keyboard"
        case .blocked: "hand.raised"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch proposal.state {
        case .awaitingApproval: Theme.accent
        case .finished(let status, let timedOut): (status == 0 && !timedOut) ? Theme.success : Theme.danger
        case .failed: Theme.danger
        default: Theme.textMuted
        }
    }
}
