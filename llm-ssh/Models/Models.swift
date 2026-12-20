import Foundation

// Plain data for the mocked UI. Nothing here talks to a network or a shell.

nonisolated enum BadgeTint: Hashable, Sendable { case green, amber, blue }

nonisolated enum HostStatus: Hashable, Sendable {
    case live(tabs: Int)
    case lastSeen(String)
}

nonisolated struct Host: Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    /// Short OS tag shown in the tile, e.g. "R9" for Rocky 9.
    var badge: String
    var tint: BadgeTint
    var address: String
    var os: String
    var status: HostStatus
    var group: String

    var user: String {
        if let at = address.firstIndex(of: "@") { return String(address[..<at]) }
        return "agupta"
    }
}

nonisolated struct HostGroup: Identifiable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var hostCount: Int
    var downCount: Int
}

// MARK: Terminal

nonisolated enum OutputStyle: Hashable, Sendable { case normal, secondary, error, muted, success }

nonisolated struct OutputSegment: Hashable, Sendable {
    var text: String
    var style: OutputStyle = .secondary
}

nonisolated struct AIAction: Identifiable, Hashable, Sendable {
    nonisolated enum Kind: Hashable, Sendable { case reviewFix, showLine }

    var id = UUID()
    var title: String
    var isPrimary: Bool
    var kind: Kind
}

nonisolated struct AICard: Hashable, Sendable {
    var title: String
    var markdown: String
    var actions: [AIAction] = []
    /// Replaces the action buttons once the user has acted on the card.
    var resolution: String?
}

nonisolated struct TerminalEntry: Identifiable, Hashable, Sendable {
    nonisolated enum Kind: Hashable, Sendable {
        case command(String)
        case output([OutputSegment])
        case question(String)
        case ai(AICard)
        case thinking
    }

    var id = UUID()
    var kind: Kind

    static func command(_ text: String) -> TerminalEntry {
        TerminalEntry(kind: .command(text))
    }

    static func output(_ text: String, _ style: OutputStyle = .secondary) -> TerminalEntry {
        TerminalEntry(kind: .output([OutputSegment(text: text, style: style)]))
    }

    static func output(_ segments: [OutputSegment]) -> TerminalEntry {
        TerminalEntry(kind: .output(segments))
    }

    static func ai(_ card: AICard) -> TerminalEntry {
        TerminalEntry(kind: .ai(card))
    }
}

// MARK: Approval

nonisolated enum RiskLevel: String, Hashable, Sendable {
    case low = "Low risk"
    case medium = "Medium risk"
    case high = "High risk"
}

nonisolated struct DiffLine: Identifiable, Hashable, Sendable {
    nonisolated enum Kind: Hashable, Sendable { case context, removed, added }

    var id = UUID()
    var number: Int
    var kind: Kind
    var text: String
}

nonisolated struct FileDiff: Hashable, Sendable {
    var file: String
    var summary: String
    var lines: [DiffLine]
}

nonisolated struct ImpactStat: Identifiable, Hashable, Sendable {
    nonisolated enum Tone: Hashable, Sendable { case neutral, good, bad }

    var id: String { label }
    var label: String
    var value: String
    var tone: Tone = .neutral
}

nonisolated struct ProposedChange: Identifiable, Hashable, Sendable {
    nonisolated enum Origin: Hashable, Sendable {
        /// Raised from an AI card in a terminal; the card's entry id.
        case terminalCard(UUID)
        case agent
    }

    var id = UUID()
    var title: String
    var risk: RiskLevel
    var summary: String
    var diff: FileDiff?
    var commands: [String]
    var stats: [ImpactStat]
    /// Mock output appended to the terminal once approved.
    var resultOutput: [TerminalEntry] = []
    var origin: Origin
}

// MARK: Agent task

nonisolated enum HostRunState: Hashable, Sendable { case done, waiting, running, pending }

nonisolated struct HostProgress: Identifiable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var state: HostRunState
}

nonisolated enum StepState: Hashable, Sendable { case done, needsApproval, running, pending, skipped }

nonisolated struct AgentStep: Identifiable, Hashable, Sendable {
    var id = UUID()
    var title: String
    var command: String?
    var detail: String?
    var detailIsSuccess = false
    var state: StepState
    /// Hosts this step touches; their chips follow the step's state.
    var hosts: [String] = []
    /// A step with a change waits for approval before it runs.
    var change: ProposedChange?
    /// Detail shown when the mock run completes the step.
    var doneDetail: String?
}

nonisolated enum TaskRunState: Hashable, Sendable { case running, paused, stopped, finished }

nonisolated struct AgentTask: Hashable, Sendable {
    var title: String
    var hosts: [HostProgress]
    var steps: [AgentStep]
    var state: TaskRunState = .running
    var elapsed: Int = 0
}

// MARK: Keys

nonisolated struct Identity: Identifiable, Hashable, Sendable {
    nonisolated enum Kind: Hashable, Sendable { case secureEnclave, certificate, imported }

    var id = UUID()
    var name: String
    var detail: String
    var kind: Kind
}
