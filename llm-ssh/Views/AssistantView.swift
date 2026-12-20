import SwiftUI

/// The (still mocked) AI assistant for a session, shown as a sheet over the live terminal.
struct AssistantView: View {
    @Bindable var session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(session.entries) { entry in
                            TerminalEntryView(entry: entry, host: session.host) { action in
                                session.handle(action, from: entry.id)
                            }
                            .id(entry.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: session.entries.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            .background(Theme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .navigationTitle("Ask Tern")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .status) {
                    Text("Preview: answers are simulated")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .sheet(item: $session.pendingChange) { change in
                ApprovalSheet(change: change) { commands in
                    session.approve(change, commands: commands)
                } onReject: {
                    session.reject(change)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(session.suggestions, id: \.self) { suggestion in
                        Button(suggestion) { session.ask(suggestion) }
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Theme.surface))
                            .overlay(Capsule().strokeBorder(Theme.border))
                            .buttonStyle(.plain)
                    }
                }
            }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    TextField("Ask Tern", text: $session.draft,
                              prompt: Text(session.placeholder).foregroundStyle(Theme.textMuted))
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.text)
                        .plainTextInput()
                        .focused($inputFocused)
                        .submitLabel(.send)
                        .onSubmit { session.submitDraft() }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .card(radius: 12, stroke: Theme.accent)

                Button {
                    session.submitDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 44, height: 44)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent))
                }
                .buttonStyle(.plain)
                .disabled(session.draft.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Theme.bar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }
}

// MARK: - Entries

struct PromptLine: View {
    let host: SessionHost
    let command: String?
    var showCursor = false
    @State private var cursorOn = true

    var body: some View {
        HStack(spacing: 0) {
            Text("\(Text("\(host.user)@\(host.name)").foregroundStyle(Theme.success))\(Text(":~$ ").foregroundStyle(Theme.textMuted))\(command ?? "")")
                .foregroundStyle(Theme.text)
            if showCursor {
                Rectangle()
                    .fill(Theme.text)
                    .frame(width: 8, height: 15)
                    .opacity(cursorOn ? 1 : 0)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 0.6).repeatForever()) { cursorOn = false }
                    }
            }
        }
        .font(.mono(12.5))
        .lineSpacing(4)
    }
}

struct TerminalEntryView: View {
    let entry: TerminalEntry
    let host: SessionHost
    var onAction: (AIAction) -> Void

    var body: some View {
        switch entry.kind {
        case .command(let command):
            PromptLine(host: host, command: command)
                .textSelection(.enabled)
        case .output(let segments):
            segments.reduce(Text("")) { text, segment in
                Text("\(text)\(Text(segment.text).foregroundStyle(segment.style.color))")
            }
            .font(.mono(12.5))
            .lineSpacing(4)
            .textSelection(.enabled)
        case .question(let prompt):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "sparkle").font(.system(size: 11))
                Text(prompt).font(.system(size: 13.5, weight: .medium))
            }
            .foregroundStyle(Theme.accent)
            .padding(.top, 8)
        case .ai(let card):
            AICardView(card: card, onAction: onAction)
        case .thinking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Theme.accent)
                Text("Thinking…").font(.system(size: 13)).foregroundStyle(Theme.textMuted)
            }
            .padding(.vertical, 8)
        }
    }
}

struct AICardView: View {
    let card: AICard
    var onAction: (AIAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(card.title, systemImage: "sparkle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text(AttributedString.tern(markdown: card.markdown))
                .font(.system(size: 13.5))
                .lineSpacing(2)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if let resolution = card.resolution {
                Label(resolution, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(resolution == "Rejected" ? Theme.textMuted : Theme.success)
            } else if !card.actions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(card.actions) { action in
                        Button(action.title) { onAction(action) }
                            .buttonStyle(.tern(action.isPrimary ? .primary : .secondary, height: 36, radius: 10, expand: false))
                            .font(.system(size: 13, weight: action.isPrimary ? .semibold : .regular))
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 12, stroke: Theme.warnBorder)
        .padding(.vertical, 10)
    }
}

#Preview {
    AssistantView(session: TerminalSession(host: SessionHost(name: "web-01", user: "agupta", os: "Rocky 9"), model: nil))
        .previewEnvironment()
}
