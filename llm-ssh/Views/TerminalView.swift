import SwiftUI

struct TerminalView: View {
    @Bindable var session: TerminalSession
    @FocusState private var inputFocused: Bool

    private let keys = ["esc", "tab", "ctrl", "↑", "↓", "|", "~"]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(session.entries) { entry in
                        TerminalEntryView(entry: entry, host: session.host) { action in
                            session.handle(action, from: entry.id)
                        }
                        .id(entry.id)
                    }
                    PromptLine(host: session.host, command: nil, showCursor: true)
                        .id("cursor")
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: session.entries.count) {
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("cursor", anchor: .bottom) }
            }
            .onChange(of: session.selectedTab) {
                proxy.scrollTo("cursor", anchor: .bottom)
            }
        }
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .navigationTitle(session.host.name)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(session.host.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    Text("● connected · \(session.latencyMs) ms · \(session.transport)")
                        .font(.mono(11))
                        .foregroundStyle(Theme.success)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                tabSwitcher
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(Theme.background, for: .navigationBar)
        #endif
        .sheet(item: $session.pendingChange) { change in
            ApprovalSheet(change: change) { commands in
                session.approve(change, commands: commands)
            } onReject: {
                session.reject(change)
            }
        }
    }

    private var tabSwitcher: some View {
        HStack(spacing: 6) {
            ForEach(session.tabs.indices, id: \.self) { index in
                let selected = index == session.selectedTab
                Button("\(index + 1)") { session.selectedTab = index }
                    .font(.mono(12, weight: .medium))
                    .foregroundStyle(selected ? Theme.text : Theme.textMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.surfaceRaised : .clear))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? .clear : Theme.border))
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tab \(index + 1)")
            }
            Button {
                session.newTab()
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textMuted)
            .accessibilityLabel("New tab")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(keys, id: \.self) { key in
                        Button(key) { press(key) }
                            .font(.mono(13, weight: .medium))
                            .foregroundStyle(key == "ctrl" && session.ctrlLatched ? Theme.onAccent : Theme.text)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(
                                key == "ctrl" && session.ctrlLatched ? Theme.accent : Theme.surfaceRaised
                            ))
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(Theme.background)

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
                inputRow
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .background(Theme.bar)
            .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
        }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            Button {
                session.shellMode.toggle()
            } label: {
                Text("$_")
                    .font(.mono(14, weight: .semibold))
                    .foregroundStyle(session.shellMode ? Theme.accent : Theme.textMuted)
                    .frame(width: 44, height: 44)
                    .card(radius: 12, stroke: session.shellMode ? Theme.accent : Theme.border)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.shellMode ? "Switch to AI input" : "Switch to raw shell input")

            HStack(spacing: 8) {
                Image(systemName: session.shellMode ? "chevron.right" : "sparkle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(session.shellMode ? Theme.success : Theme.accent)
                TextField(session.shellMode ? "Shell command" : "Ask Tern", text: $session.draft,
                          prompt: Text(session.placeholder).foregroundStyle(Theme.textMuted))
                    .font(session.shellMode ? .mono(14) : .system(size: 15))
                    .foregroundStyle(Theme.text)
                    .plainTextInput()
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit { session.submitDraft() }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .card(radius: 12, stroke: session.shellMode ? Theme.border : Theme.accent)

            Button {
                if session.draft.isEmpty {
                    // Mock dictation: fills in a sample question.
                    session.draft = "Why did nginx fail to restart?"
                    inputFocused = true
                } else {
                    session.submitDraft()
                }
            } label: {
                Image(systemName: session.draft.isEmpty ? "mic" : "arrow.up")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.draft.isEmpty ? "Dictate" : "Send")
        }
    }

    private func press(_ key: String) {
        switch key {
        case "ctrl": session.ctrlLatched.toggle()
        case "esc": session.draft = ""
        case "↑": session.recallHistory()
        case "|", "~": session.draft += key
        default: break
        }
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
    NavigationStack {
        TerminalView(session: TerminalSession(host: SessionHost(name: "web-01", user: "agupta", os: "Rocky 9"), model: nil))
    }
    .previewEnvironment()
}
