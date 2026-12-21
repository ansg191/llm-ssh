import ClaudeForFoundationModels
import Foundation
import FoundationModels
import LocalAuthentication
import Observation
import SwiftData

/// A command the assistant wants to run, and what became of it.
@Observable
final class CommandProposal: Identifiable {
    enum State: Equatable {
        /// The safety-check model is judging whether it's read-only.
        case checking
        case awaitingApproval
        case running
        case finished(exitStatus: Int?, timedOut: Bool)
        case rejected
        case typedInTerminal
        case blocked(String)
        case failed(String)
    }

    enum Decision { case run, reject, typeInTerminal }

    let id = UUID()
    let command: String
    let purpose: String
    /// Seconds before the command is stopped; 0 for no limit.
    let timeLimit: Int
    var autoApproved: Bool
    /// What the safety-check model said, when it was asked.
    var safetyNote: String?
    var safetyNoteApproved = false
    let needsBiometrics: Bool
    var state: State
    var output = ""
    var outputTruncated = false

    @ObservationIgnored fileprivate var decision: CheckedContinuation<Decision, Never>?

    init(command: String, purpose: String, timeLimit: Int, autoApproved: Bool, needsBiometrics: Bool, checking: Bool = false) {
        self.command = command
        self.purpose = purpose
        self.timeLimit = timeLimit
        self.autoApproved = autoApproved
        self.needsBiometrics = needsBiometrics
        state = autoApproved ? .running : checking ? .checking : .awaitingApproval
    }

    fileprivate func resolve(_ answer: Decision) {
        decision?.resume(returning: answer)
        decision = nil
    }
}

/// One row of the assistant conversation.
enum AssistantItem: Identifiable {
    case user(UUID, String)
    case reply(UUID, String)
    case readTerminal(UUID, lines: Int)
    case command(CommandProposal)
    case notice(UUID, String)
    /// A neutral status line, such as a model switch.
    case info(UUID, String)

    var id: UUID {
        switch self {
        case .user(let id, _), .reply(let id, _), .readTerminal(let id, _), .notice(let id, _), .info(let id, _): id
        case .command(let proposal): proposal.id
        }
    }
}

/// What the assistant knows about the server it's helping with.
struct AssistantHost: Equatable {
    var name: String
    var address: String
    var os: String
    var isProd: Bool

    init(_ host: HostRecord) {
        name = host.name
        address = host.address
        os = host.osFamily == .other ? "unknown" : "\(host.osFamily.displayName) \(host.osVersion)".trimmingCharacters(in: .whitespaces)
        isProd = host.effectiveIsProd
    }
}

/// The AI assistant for one host: a Foundation Models session with tools that read the
/// terminal and run commands over SSH, gated by the user's AI settings.
@Observable
final class AssistantSession {
    private(set) var items: [AssistantItem] = []
    private(set) var isResponding = false
    var draft = ""
    private(set) var host: AssistantHost

    @ObservationIgnored private weak var shell: ShellSession?
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var session: LanguageModelSession?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var usesOnDeviceModel = false
    /// Which backend the current session was built for; a change rebuilds it on the next question.
    @ObservationIgnored private var sessionBackend: String?
    /// Safety-check answers, by model and command, so repeats don't ask again.
    @ObservationIgnored private var safetyVerdicts: [String: SafetyVerdict] = [:]
    /// Streaming state: the reply row being filled, and how much of this turn's text earlier rows already show.
    @ObservationIgnored private var replyID: UUID?
    @ObservationIgnored private var turnText = ""
    @ObservationIgnored private var shownCount = 0

    init(host: HostRecord, shell: ShellSession, settings: AppSettings) {
        self.host = AssistantHost(host)
        self.shell = shell
        self.settings = settings
    }

    /// The latest question and everything that answered it.
    var currentTurn: [AssistantItem] {
        guard let start = items.lastIndex(where: { if case .user = $0 { true } else { false } }) else { return items }
        return Array(items[start...])
    }

    var awaitingApproval: Bool {
        items.contains { item in
            if case .command(let proposal) = item { proposal.state == .awaitingApproval } else { false }
        }
    }

    func update(host record: HostRecord) {
        let next = AssistantHost(record)
        if next != host { host = next }
    }

    var isConnected: Bool { shell?.phase == .connected }

    /// The model the next question goes to, for headers and the empty state.
    var plannedModelName: String? {
        switch settings.provider {
        case .anthropic where settings.hasAPIKey(for: .anthropic): return claudeModel.displayName
        case .custom where !settings.customEndpoint.isEmpty: return "\(claudeModel.displayName) · custom endpoint"
        default: break
        }
        if settings.offlineFallback == .onDevice, SystemLanguageModel.default.isAvailable { return "On-device model" }
        return nil
    }

    /// Whether the user can pick a Claude model right now (a Claude provider is set up).
    var canChooseModel: Bool {
        switch settings.provider {
        case .anthropic: settings.hasAPIKey(for: .anthropic)
        case .custom: !settings.customEndpoint.isEmpty
        }
    }

    /// The assistant's Claude model. Changing it mid-conversation keeps the conversation.
    var claudeModel: ClaudeModelChoice {
        get { settings.model(for: .assistant) }
        set { settings.setModel(newValue, for: .assistant) }
    }

    private var plannedBackend: String? {
        switch settings.provider {
        case .anthropic where settings.hasAPIKey(for: .anthropic): return "anthropic|\(claudeModel.rawValue)"
        case .custom where !settings.customEndpoint.isEmpty: return "custom|\(settings.customEndpoint)|\(claudeModel.rawValue)"
        default: break
        }
        if settings.offlineFallback == .onDevice, SystemLanguageModel.default.isAvailable { return "on-device" }
        return nil
    }

    // MARK: Command bar

    /// What the user typed into the command bar.
    var commandDraft = ""
    private(set) var isGenerating = false
    private(set) var generationError: String?
    @ObservationIgnored private var generationTask: Task<Void, Never>?

    /// Turns the command-bar description into one shell command and types it at the prompt
    /// of the current tab, without pressing Return. Calls `onInserted` once it's there.
    func generateCommand(onInserted: @escaping () -> Void) {
        let description = commandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, !isGenerating else { return }
        guard let shell, shell.phase == .connected else {
            generationError = "Not connected."
            return
        }
        generationError = nil
        isGenerating = true
        generationTask = Task {
            defer {
                isGenerating = false
                generationTask = nil
            }
            do {
                let raw = try await commandFor(description, shell: shell)
                try Task.checkCancellation()
                guard let command = Self.singleLine(raw) else {
                    generationError = "The model didn't return a command. Try describing it differently."
                    return
                }
                switch shell.insertCommand(command) {
                case .inserted:
                    commandDraft = ""
                    onInserted()
                case .fullScreenApp:
                    generationError = "A full-screen program is running. Quit it, then try again."
                case .notAtPrompt:
                    generationError = "The terminal isn't at a shell prompt. Finish or quit what's running, then try again."
                case .noTerminal:
                    generationError = "No terminal is open."
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { generationError = describe(error) }
            }
        }
    }

    func cancelGeneration() {
        generationTask?.cancel()
    }

    func clearGenerationError() {
        generationError = nil
    }

    private func commandFor(_ description: String, shell: ShellSession) async throws -> String {
        let (model, onDevice) = try backendModel(for: .commandBar)
        // The on-device model's context window is small; Claude gets much more of the screen.
        let terminal = shell.recentTerminalText(lines: onDevice ? 40 : 256)
        let session = LanguageModelSession(
            model: model,
            instructions: Prompt.commandBarInstructions.text(host.name, host.address, host.os)
        )
        var prompt = ""
        if let terminal, !terminal.isEmpty {
            prompt += Prompt.commandBarTerminalContext.text(settings.redactSecrets ? SecretRedactor.redact(terminal) : terminal)
        }
        prompt += Prompt.commandBarRequest.text(description)
        return try await session.respond(to: prompt, generating: GeneratedCommand.self).content.command
    }

    /// One line, with no control characters, so typing it can never press Return.
    nonisolated static func singleLine(_ raw: String) -> String? {
        var lines = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("\u{60}\u{60}\u{60}") }
        lines = lines.map { line in
            var line = line
            if line.hasPrefix("$ ") { line.removeFirst(2) }
            if line.count >= 2, line.hasPrefix("\u{60}"), line.hasSuffix("\u{60}") { line = String(line.dropFirst().dropLast()) }
            return line
        }
        let joined = lines.joined(separator: " && ")
        let clean = String(String.UnicodeScalarView(joined.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }

    // MARK: Conversation

    func send(_ text: String? = nil) {
        let prompt = (text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isResponding else { return }
        if text == nil { draft = "" }
        if session != nil, !isResponding, let backend = plannedBackend, backend != sessionBackend, let name = plannedModelName {
            items.append(.info(UUID(), "Switched to \(name)"))
        }
        items.append(.user(UUID(), prompt))
        isResponding = true
        task = Task {
            await respond(to: prompt)
            isResponding = false
            task = nil
        }
    }

    func stop() {
        task?.cancel()
        for case .command(let proposal) in items { proposal.resolve(.reject) }
    }

    /// Starts over: forgets the conversation and picks up changed settings.
    func reset() {
        stop()
        items = []
        session = nil
        sessionBackend = nil
    }

    func decide(_ proposal: CommandProposal, _ decision: CommandProposal.Decision) {
        proposal.resolve(decision)
    }

    private func respond(to prompt: String) async {
        replyID = nil
        turnText = ""
        shownCount = 0
        do {
            let session = try languageSession()
            for try await snapshot in session.streamResponse(to: prompt) {
                show(Self.text(of: snapshot.transcriptEntries, fallback: snapshot.content))
            }
        } catch is CancellationError {
            items.append(.notice(UUID(), "Stopped."))
        } catch {
            if Task.isCancelled {
                items.append(.notice(UUID(), "Stopped."))
            } else {
                items.append(.notice(UUID(), describe(error)))
            }
        }
        replyID = nil
    }

    /// All response text produced so far in this turn, across tool calls.
    private static func text(of entries: ArraySlice<Transcript.Entry>, fallback: String) -> String {
        var parts: [String] = []
        for entry in entries {
            guard case .response(let response) = entry else { continue }
            for segment in response.segments {
                if case .text(let text) = segment { parts.append(text.content) }
            }
        }
        return parts.isEmpty ? fallback : parts.joined()
    }

    private func show(_ text: String) {
        turnText = text
        guard text.count > shownCount else { return }
        let visible = String(text.dropFirst(shownCount))
        if let replyID, let index = items.lastIndex(where: { $0.id == replyID }) {
            items[index] = .reply(replyID, visible)
        } else if !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let id = UUID()
            replyID = id
            items.append(.reply(id, visible))
        }
    }

    /// Ends the current reply row so tool activity shows below it, in order.
    private func closeReply() {
        shownCount = turnText.count
        replyID = nil
    }

    // MARK: Model

    private func languageSession() throws -> LanguageModelSession {
        let backend = plannedBackend
        if let session, backend == sessionBackend { return session }
        // A model change keeps the conversation: the new session starts from the old transcript.
        let transcript = session?.transcript
        let bridge = AssistantBridge(self)
        let tools: [any Tool] = [ReadTerminalTool(bridge: bridge), RunCommandTool(bridge: bridge)]
        let instructions = Self.instructions(for: host)
        let (model, onDevice) = try backendModel(for: .assistant)
        let session = if let transcript {
            LanguageModelSession(model: model, tools: tools, transcript: transcript)
        } else {
            LanguageModelSession(model: model, tools: tools, instructions: instructions)
        }
        usesOnDeviceModel = onDevice
        self.session = session
        sessionBackend = backend
        return session
    }

    /// The model the settings point at: Claude when a provider is set up, else the on-device model.
    private func backendModel(for feature: AIFeature) throws -> (model: any LanguageModel, onDevice: Bool) {
        if let claude = try makeClaudeModel(settings.model(for: feature)) { return (claude, false) }
        if settings.offlineFallback == .onDevice, SystemLanguageModel.default.isAvailable {
            return (SystemLanguageModel.default, true)
        }
        throw AssistantError.notConfigured
    }

    private func makeClaudeModel(_ choice: ClaudeModelChoice) throws -> ClaudeLanguageModel? {
        let key = (try Keychain.get(service: AppSettings.apiKeyService, account: settings.provider.rawValue))
            .flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch settings.provider {
        case .anthropic:
            guard let key, !key.isEmpty else { return nil }
            return ClaudeLanguageModel(name: choice.model, auth: .apiKey(key), fallbacks: choice.fallbacks)
        case .custom:
            let endpoint = settings.customEndpoint.trimmingCharacters(in: .whitespaces)
            guard !endpoint.isEmpty else { return nil }
            guard let url = URL(string: endpoint), url.scheme == "https", url.host() != nil else {
                throw AssistantError.badEndpoint
            }
            let headers = key.map { $0.isEmpty ? [:] : ["x-api-key": $0] } ?? [:]
            return ClaudeLanguageModel(name: choice.model, auth: .proxied(headers: headers), baseURL: url)
        }
    }

    private static func instructions(for host: AssistantHost) -> String {
        Prompt.assistantInstructions.text(
            host.name, host.address, host.os,
            (host.isProd ? Prompt.assistantProdNote : Prompt.assistantNotProdNote).text()
        )
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? AssistantError { return error.localizedDescription }
        if case ClaudeError.missingCredential = error { return "Claude needs an API key. Add one in Keys → AI provider." }
        if let error = error as? LanguageModelError {
            switch error {
            case .rateLimited: return "The model is rate limited right now. Try again in a minute."
            case .contextSizeExceeded: return "This conversation is too long for the model. Start a new one."
            case .refusal: return "The model declined to help with that."
            case .guardrailViolation: return "The on-device model's safety rules blocked this. An Anthropic API key gives better results."
            case .timeout: return "The model took too long to answer. Try again."
            default: return error.localizedDescription
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: return "No internet connection."
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }

    // MARK: Tools

    fileprivate func readTerminal(lines requested: Int) -> String {
        let cap = usesOnDeviceModel ? 60 : 400
        let count = min(max(requested, 10), cap)
        closeReply()
        guard let shell, let text = shell.recentTerminalText(lines: count) else {
            return Prompt.readTerminalNoTerminal.text()
        }
        let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        items.append(.readTerminal(UUID(), lines: lines))
        let body = settings.redactSecrets ? SecretRedactor.redact(text) : text
        return Prompt.readTerminalResult.text(String(lines), body)
    }

    /// Commands the safety-check model may judge. Very long ones always go to the user.
    nonisolated static func mayAskSafetyModel(_ command: String) -> Bool {
        command.count <= 2_000
    }

    /// Asks the safety-check model whether the command can run without the user, given what the
    /// user asked for. It sees the user's messages, earlier commands (no output, which could carry
    /// injected instructions), the assistant's stated purpose and the command. Claude only: the
    /// on-device model isn't reliable enough to approve commands. Nil when no Claude provider is
    /// set up or the check fails, so the user decides.
    private func safetyVerdict(for proposal: CommandProposal) async -> SafetyVerdict? {
        var requests: [String] = []
        var earlier: [String] = []
        for item in items {
            switch item {
            case .user(_, let text):
                requests.append("- " + String(text.prefix(1_000)))
            case .command(let other) where other !== proposal:
                switch other.state {
                case .finished: earlier.append("- ran: " + other.command)
                case .rejected: earlier.append("- the user rejected: " + other.command)
                case .typedInTerminal: earlier.append("- typed into the user's terminal for them to run: " + other.command)
                default: break
                }
            default:
                break
            }
        }
        let none = Prompt.safetyCheckNone.text()
        let request = Prompt.safetyCheckRequest.text(
            host.os,
            (host.isProd ? Prompt.safetyCheckProdNote : Prompt.safetyCheckNotProdNote).text(),
            requests.suffix(8).joined(separator: "\n").nilIfEmpty ?? none,
            earlier.suffix(10).joined(separator: "\n").nilIfEmpty ?? none,
            proposal.purpose.nilIfEmpty ?? none,
            proposal.command
        )
        let choice = settings.model(for: .safetyCheck)
        let key = "\(choice.rawValue)|\(request)"
        if let cached = safetyVerdicts[key] { return cached }
        guard let model = try? makeClaudeModel(choice) else { return nil }
        let session = LanguageModelSession(model: model, instructions: Prompt.safetyCheckInstructions.text())
        do {
            let verdict = try await session.respond(to: request, generating: SafetyVerdict.self).content
            safetyVerdicts[key] = verdict
            return verdict
        } catch {
            return nil
        }
    }

    static let defaultTimeLimit = 300
    static let timeLimitRange = 5...3600

    fileprivate func runCommand(_ raw: String, purpose: String, timeoutSeconds: Int?) async -> String {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return Prompt.runCommandNoCommand.text() }
        // 0 means no limit; anything else is kept within the allowed range.
        let requested = timeoutSeconds ?? Self.defaultTimeLimit
        let timeLimit = requested == 0 ? 0 : min(max(requested, Self.timeLimitRange.lowerBound), Self.timeLimitRange.upperBound)
        closeReply()
        var autoRun = settings.autoRunReadOnly && CommandSafety.isReadOnly(command)
        let biometrics = settings.biometricsForSudo && CommandSafety.needsBiometrics(command)
        let askModel = !autoRun && settings.autoRunReadOnly && settings.modelSafetyCheck
            && canChooseModel && Self.mayAskSafetyModel(command)
        let proposal = CommandProposal(command: command, purpose: purpose, timeLimit: timeLimit,
                                       autoApproved: autoRun, needsBiometrics: biometrics, checking: askModel)
        items.append(.command(proposal))

        if host.isProd && !settings.agentOnProd {
            proposal.state = .blocked("Not run: Tern doesn't run commands on production hosts. You can allow it in Keys → AI.")
            return Prompt.runCommandProdBlocked.text()
        }
        guard let shell, shell.phase == .connected else {
            proposal.state = .blocked("Not run: the session isn't connected.")
            return Prompt.runCommandNotConnected.text()
        }

        // The fixed rules didn't recognize it: ask the safety-check model, which judges the command
        // against what the user asked for, like Claude Code's auto mode.
        var checkReason: String?
        if askModel {
            if let verdict = await safetyVerdict(for: proposal), !Task.isCancelled {
                let name = settings.model(for: .safetyCheck).shortName
                proposal.safetyNoteApproved = verdict.verdict == .allow
                switch verdict.verdict {
                case .allow:
                    proposal.safetyNote = "Approved by \(name): \(verdict.reason)"
                    autoRun = true
                    proposal.autoApproved = true
                case .deny:
                    proposal.safetyNote = "Needs your OK: \(verdict.reason)"
                    checkReason = verdict.reason
                }
            }
            proposal.state = autoRun ? .running : .awaitingApproval
        }

        if !autoRun {
            let decision = await withTaskCancellationHandler {
                await withCheckedContinuation { proposal.decision = $0 }
            } onCancel: {
                Task { @MainActor in proposal.resolve(.reject) }
            }
            switch decision {
            case .reject:
                proposal.state = .rejected
                return checkReason.map { Prompt.runCommandRejectedAfterCheck.text($0) } ?? Prompt.runCommandRejected.text()
            case .typeInTerminal:
                shell.typeInTerminal(command)
                proposal.state = .typedInTerminal
                return Prompt.runCommandTypedInTerminal.text()
            case .run:
                break
            }
        }
        // Face ID still guards sudo and deletes, also when the safety check approved them.
        if biometrics {
            let context = LAContext()
            let ok = (try? await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Run \u{201C}\(command)\u{201D} on \(host.name)"
            )) ?? false
            guard ok else {
                proposal.state = .failed("Not run: Face ID didn't confirm.")
                return Prompt.runCommandFaceIDDeclined.text()
            }
        }

        proposal.state = .running
        do {
            let result = try await shell.exec(command, timeLimit: timeLimit)
            proposal.output = result.output
            proposal.outputTruncated = result.truncated
            proposal.state = .finished(exitStatus: result.exitStatus, timedOut: result.timedOut)
            return Self.report(result, timeLimit: timeLimit, redact: settings.redactSecrets)
        } catch {
            let message = SSHConnection.describe(error).localizedDescription
            proposal.state = .failed(message)
            return Prompt.runCommandCouldNotRun.text(message)
        }
    }

    private static func report(_ result: SSHExecResult, timeLimit: Int, redact: Bool) -> String {
        var output = redact ? SecretRedactor.redact(result.output) : result.output
        let limit = 12_000
        if output.count > limit {
            let omitted = output.count - limit
            output = String(output.prefix(2_000)) + Prompt.runCommandOutputOmitted.text(String(omitted)) + String(output.suffix(limit - 2_000))
        }
        let status: String
        if result.timedOut {
            status = Prompt.runCommandTimedOut.text(String(timeLimit))
        } else if let code = result.exitStatus {
            status = Prompt.runCommandExitStatus.text(String(code))
        } else {
            status = Prompt.runCommandNoExitStatus.text()
        }
        let body = output.isEmpty ? Prompt.runCommandNoOutput.text() : Prompt.runCommandOutput.text(output)
        return Prompt.runCommandResult.text(status, body)
    }
}

extension ClaudeModelChoice {
    var model: ClaudeModel {
        switch self {
        case .opus5_5: .opus5_5
        case .sonnet5_5: .sonnet5_5
        case .haiku5_5: .haiku5_5
        // Not built into ClaudeForFoundationModels 0.2.3; same request surface as Fable 5.1.
        case .fable5_2:
            ClaudeModel(id: rawValue, capabilities: .init(
                effortLevels: [.low, .medium, .high, .xhigh, .max],
                adaptiveThinking: true,
                structuredOutput: true,
                imageInput: true
            ))
        }
    }

    /// Server-side fallbacks retry a declined request (server work can trip the cyber classifier)
    /// on the model the API picks for that policy area. Haiku has no server-side fallback.
    var fallbacks: ClaudeFallbacks {
        self == .haiku5_5 ? [] : .serverDefault
    }
}

enum AssistantError: LocalizedError {
    case notConfigured
    case badEndpoint

    var errorDescription: String? {
        switch self {
        case .notConfigured: "No model is set up. Add an Anthropic API key in Keys → AI provider, or turn on the on-device fallback."
        case .badEndpoint: "The custom endpoint must be an https:// URL."
        }
    }
}

// MARK: - Tools

/// Lets tools, which run off the main actor, reach the assistant without keeping it alive.
nonisolated final class AssistantBridge: @unchecked Sendable {
    @MainActor private weak var assistant: AssistantSession?

    @MainActor init(_ assistant: AssistantSession) {
        self.assistant = assistant
    }

    @MainActor func readTerminal(lines: Int) -> String {
        assistant?.readTerminal(lines: lines) ?? Prompt.assistantClosed.text()
    }

    @MainActor func runCommand(_ command: String, purpose: String, timeoutSeconds: Int?) async -> String {
        guard let assistant else { return Prompt.assistantClosed.text() }
        return await assistant.runCommand(command, purpose: purpose, timeoutSeconds: timeoutSeconds)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

@Generable
nonisolated struct SafetyVerdict {
    @Generable
    enum Verdict {
        case allow
        case deny
    }

    @Guide(description: Prompt.guideSafetyVerdictVerdict.text())
    var verdict: Verdict
    @Guide(description: Prompt.guideSafetyVerdictReason.text())
    var reason: String
}

@Generable
nonisolated struct GeneratedCommand {
    @Guide(description: Prompt.guideGeneratedCommandCommand.text())
    var command: String
}

nonisolated struct ReadTerminalTool: Tool {
    let name = "read_terminal"
    let description = Prompt.toolReadTerminalDescription.text()

    @Generable
    nonisolated struct Arguments {
        @Guide(description: Prompt.guideReadTerminalLines.text())
        var lines: Int
    }

    let bridge: AssistantBridge

    @concurrent func call(arguments: Arguments) async throws -> String {
        await bridge.readTerminal(lines: arguments.lines)
    }
}

nonisolated struct RunCommandTool: Tool {
    let name = "run_command"
    let description = Prompt.toolRunCommandDescription.text()

    @Generable
    nonisolated struct Arguments {
        @Guide(description: Prompt.guideRunCommandCommand.text())
        var command: String
        @Guide(description: Prompt.guideRunCommandPurpose.text())
        var purpose: String
        @Guide(description: Prompt.guideRunCommandTimeoutSeconds.text())
        var timeoutSeconds: Int?
    }

    let bridge: AssistantBridge

    @concurrent func call(arguments: Arguments) async throws -> String {
        await bridge.runCommand(arguments.command, purpose: arguments.purpose, timeoutSeconds: arguments.timeoutSeconds)
    }
}
