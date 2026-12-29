import ClaudeForFoundationModels
import Foundation
import FoundationModels

/// Builds language models from the user's AI settings, plus the pieces every feature that runs
/// commands shares: time limits, the safety check and the report the model reads.
enum AIBackend {
  /// Why there is no model to use.
  enum Failure: LocalizedError {
    case notConfigured
    case badEndpoint

    var errorDescription: String? {
      switch self {
      case .notConfigured:
        """
        No model is set up. Add an Anthropic API key in Keys → Provider, or turn on the \
        on-device fallback.
        """
      case .badEndpoint: "The custom endpoint must be an https:// URL."
      }
    }
  }

  /// Whether a Claude provider is set up.
  static func hasClaude(_ settings: AppSettings) -> Bool {
    switch settings.provider {
    case .anthropic: settings.hasAPIKey(for: .anthropic)
    case .custom: !settings.customEndpoint.isEmpty
    }
  }

  static func claudeModel(
    _ choice: ClaudeModelChoice,
    settings: AppSettings
  ) throws -> ClaudeLanguageModel? {
    let key =
      (try Keychain.get(service: AppSettings.apiKeyService, account: settings.provider.rawValue))
      .flatMap { String(data: $0, encoding: .utf8) }?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    switch settings.provider {
    case .anthropic:
      guard let key, !key.isEmpty else { return nil }
      return ClaudeLanguageModel(
        name: choice.model,
        auth: .apiKey(key),
        fallbacks: choice.fallbacks
      )
    case .custom:
      let endpoint = settings.customEndpoint.trimmingCharacters(in: .whitespaces)
      guard !endpoint.isEmpty else { return nil }
      guard let url = URL(string: endpoint), url.scheme == "https", url.host() != nil else {
        throw Failure.badEndpoint
      }
      let headers = key.map { $0.isEmpty ? [:] : ["x-api-key": $0] } ?? [:]
      return ClaudeLanguageModel(name: choice.model, auth: .proxied(headers: headers), baseURL: url)
    }
  }

  /// The model the settings point at: Claude when a provider is set up, else the on-device model.
  static func model(
    for feature: AIFeature,
    settings: AppSettings
  ) throws -> (model: any LanguageModel, onDevice: Bool) {
    if let claude = try claudeModel(settings.model(for: feature), settings: settings) {
      return (claude, false)
    }
    if settings.offlineFallback == .onDevice, SystemLanguageModel.default.isAvailable {
      return (SystemLanguageModel.default, true)
    }
    throw Failure.notConfigured
  }

  /// What to tell the user about a failed request to the model of `provider`.
  static func describe(_ error: Error, provider: LLMProvider) -> String {
    if let error = error as? Failure { return error.localizedDescription }
    if case ClaudeError.missingCredential = error {
      // Despite its name, this is also how the package reports HTTP 401. Here it can only mean
      // that, because without an Anthropic key `claudeModel` makes no model at all.
      return switch provider {
      case .anthropic: "Anthropic rejected the API key. Check or replace it in Keys → Provider."
      case .custom: "The custom endpoint rejected the sign-in. Check the key in Keys → Provider."
      }
    }
    if let error = error as? LanguageModelError {
      switch error {
      case .rateLimited: return "The model is rate limited right now. Try again in a minute."
      case .contextSizeExceeded:
        return "This conversation is too long for the model. Start a new one."
      case .refusal: return "The model declined to help with that."
      case .guardrailViolation:
        return
          """
          The on-device model's safety rules blocked this. An Anthropic API key gives better \
          results.
          """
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

  // MARK: Commands

  static let defaultTimeLimit = 300
  static let timeLimitRange = 5...3600

  /// 0 means no limit; anything else is kept within the allowed range.
  static func timeLimit(_ requested: Int?) -> Int {
    let requested = requested ?? defaultTimeLimit
    return requested == 0
      ? 0 : min(max(requested, timeLimitRange.lowerBound), timeLimitRange.upperBound)
  }

  /// Commands the safety-check model may judge.
  ///
  /// Very long ones always go to the user.
  nonisolated static func mayAskSafetyModel(_ command: String) -> Bool {
    command.count <= 2_000
  }

  /// What the model reads about a finished command: status and output, trimmed to limit.
  nonisolated static func report(
    _ result: SSHExecResult,
    timeLimit: Int,
    redact: Bool,
    limit: Int = 12_000
  ) -> String {
    var output = redact ? SecretRedactor.redact(result.output) : result.output
    if output.count > limit {
      let omitted = output.count - limit
      let head = limit / 6
      output =
        String(output.prefix(head))
        + String(prompt: Prompts.runCommandOutputOmittedV1, String(omitted))
        + String(output.suffix(limit - head))
    }
    let status: String
    if result.timedOut {
      status = String(prompt: Prompts.runCommandTimedOutV1, String(timeLimit))
    } else if let code = result.exitStatus {
      status = String(prompt: Prompts.runCommandExitStatusV1, String(code))
    } else {
      status = String(localized: .Prompts.runCommandNoExitStatusV1)
    }
    let body =
      output.isEmpty
      ? String(localized: .Prompts.runCommandNoOutputV1)
      : String(prompt: Prompts.runCommandOutputV1, output)
    return String(prompt: Prompts.runCommandResultV1, status, body)
  }
}

/// Asks the safety-check model whether a command can run without the user, given what the user
/// asked for, like Claude Code's auto mode.
///
/// Claude only: the on-device model isn't reliable enough to approve commands. Answers are cached,
/// so repeats don't ask again.
final class SafetyChecker {
  struct Request {
    /// The OS of the server, or of each server for a task.
    var os: String
    var isProd: Bool
    /// The user's own messages, oldest first.
    var userMessages: [String]
    /// Earlier commands and what became of them (no output, which could carry injected
    /// instructions).
    var earlierCommands: [String]
    /// The assistant's stated purpose: its claim, not the user's request.
    var purpose: String
    var command: String
  }

  private let settings: AppSettings
  private var cache: [String: SafetyVerdict] = [:]

  init(settings: AppSettings) {
    self.settings = settings
  }

  /// Nil when no Claude provider is set up or the check fails, so the user decides.
  func verdict(for request: Request) async -> SafetyVerdict? {
    let none = String(localized: .Prompts.safetyCheckNoneV1)
    let prompt = String(
      prompt: Prompts.safetyCheckRequestV2,
      request.os,
      String(
        localized: request.isProd
          ? .Prompts.safetyCheckProdNoteV1 : .Prompts.safetyCheckNotProdNoteV1
      ),
      request.userMessages.suffix(8).map { "- " + String($0.prefix(1_000)) }.joined(separator: "\n")
        .nonEmpty ?? none,
      request.earlierCommands.suffix(10).map { "- " + $0 }.joined(separator: "\n").nonEmpty ?? none,
      request.purpose.nonEmpty ?? none,
      request.command
    )
    let choice = settings.model(for: .safetyCheck)
    let key = "\(choice.rawValue)|\(prompt)"
    if let cached = cache[key] { return cached }
    guard let model = try? AIBackend.claudeModel(choice, settings: settings) else { return nil }
    let session = LanguageModelSession(
      model: model,
      instructions: String(localized: .Prompts.safetyCheckInstructionsV2)
    )
    do {
      let verdict = try await session.respond(to: prompt, generating: SafetyVerdict.self).content
      cache[key] = verdict
      return verdict
    } catch {
      return nil
    }
  }
}

extension String {
  var nonEmpty: String? { isEmpty ? nil : self }
}
