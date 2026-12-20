import Foundation
import Observation

/// One mocked SSH session: its terminal tabs, the AI input and pending approvals.
@Observable
final class TerminalSession {
    let host: Host
    var tabs: [[TerminalEntry]]
    var selectedTab = 0
    var latencyMs = 23
    var transport = "mosh"
    var shellMode = false
    var ctrlLatched = false
    var draft = ""
    var suggestions: [String]
    var pendingChange: ProposedChange?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var history: [String] = []

    init(host: Host, model: AppModel) {
        self.host = host
        self.model = model
        let tabCount = if case .live(let tabs) = host.status { max(tabs, 1) } else { 1 }
        tabs = [MockData.initialEntries(for: host)]
            + Array(repeating: [TerminalEntry.output("New tab · \(host.name)", .muted)], count: tabCount - 1)
        suggestions = MockData.suggestions(for: host)
    }

    var entries: [TerminalEntry] {
        get { tabs[selectedTab] }
        set { tabs[selectedTab] = newValue }
    }

    var placeholder: String {
        shellMode ? "Type a shell command…" : "Ask, or describe a command…"
    }

    func newTab() {
        tabs.append([.output("New tab · \(host.name)", .muted)])
        selectedTab = tabs.count - 1
    }

    func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        history.append(text)
        if shellMode { run(text) } else { ask(text) }
    }

    func recallHistory() {
        if let last = history.last { draft = last }
    }

    func run(_ command: String) {
        if command == "clear" {
            entries = []
            return
        }
        entries.append(.command(command))
        entries.append(contentsOf: MockData.shellOutput(for: command, host: host))
    }

    func ask(_ prompt: String) {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let tab = selectedTab
        let thinking = TerminalEntry(kind: .thinking)
        tabs[tab].append(TerminalEntry(kind: .question(prompt)))
        tabs[tab].append(thinking)
        let provider = model?.provider ?? "your provider"
        Task {
            try? await Task.sleep(for: .milliseconds(900))
            tabs[tab].removeAll { $0.id == thinking.id }
            tabs[tab].append(contentsOf: MockData.reply(to: prompt, provider: provider))
        }
    }

    func handle(_ action: AIAction, from entryID: UUID) {
        switch action.kind {
        case .reviewFix:
            pendingChange = MockData.nginxFix(origin: .terminalCard(entryID))
        case .showLine:
            entries.append(contentsOf: MockData.configLines)
        }
    }

    func approve(_ change: ProposedChange, commands: [String]) {
        pendingChange = nil
        for command in commands { entries.append(.command(command)) }
        entries.append(contentsOf: change.resultOutput)
        if case .terminalCard(let id) = change.origin {
            updateCard(id) { $0.resolution = "Approved · ran \(commands.count) commands" }
        }
    }

    func reject(_ change: ProposedChange) {
        pendingChange = nil
        entries.append(.output("Rejected · nothing was run.", .muted))
        if case .terminalCard(let id) = change.origin {
            updateCard(id) { $0.resolution = "Rejected" }
        }
    }

    private func updateCard(_ id: UUID, _ transform: (inout AICard) -> Void) {
        for tab in tabs.indices {
            guard let index = tabs[tab].firstIndex(where: { $0.id == id }),
                  case .ai(var card) = tabs[tab][index].kind else { continue }
            transform(&card)
            tabs[tab][index].kind = .ai(card)
        }
    }
}
