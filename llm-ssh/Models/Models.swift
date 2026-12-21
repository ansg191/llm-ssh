import Foundation

// Plain data for the mocked UI. Nothing here talks to a network or a shell.

nonisolated enum BadgeTint: Hashable, Sendable { case green, amber, blue }

/// What the mocked terminal needs to know about a host.
nonisolated struct SessionHost: Hashable, Sendable {
    var name: String
    var user: String
    var os: String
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

