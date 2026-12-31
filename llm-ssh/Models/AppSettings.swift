import Foundation
import Observation

enum LLMProvider: String, CaseIterable, Identifiable {
  case anthropic
  case custom

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .anthropic: "Anthropic API"
    case .custom: "Custom endpoint"
    }
  }

  var keyPlaceholder: String {
    switch self {
    case .anthropic: "sk-ant-…"
    case .custom: "API key or token"
    }
  }
}

/// The Claude models Tern offers.
///
/// The raw value is the API model ID.
enum ClaudeModelChoice: String, CaseIterable, Identifiable {
  case opus56 = "claude-opus-5-6"
  case sonnet56 = "claude-sonnet-5-6"
  case haiku55 = "claude-haiku-5-5"
  case fable52 = "claude-fable-5-2"

  /// The model for an ID saved in the settings, maybe by an older version of Tern.
  ///
  /// A model that Tern no longer offers becomes the one that replaced it.
  init?(savedID: String) {
    switch savedID {
    case "claude-opus-5-5": self = .opus56
    case "claude-sonnet-5-5": self = .sonnet56
    default: self.init(rawValue: savedID)
    }
  }

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .opus56: "Claude Opus 5.6"
    case .sonnet56: "Claude Sonnet 5.6"
    case .haiku55: "Claude Haiku 5.5"
    case .fable52: "Claude Fable 5.2"
    }
  }

  var shortName: String {
    switch self {
    case .opus56: "Opus 5.6"
    case .sonnet56: "Sonnet 5.6"
    case .haiku55: "Haiku 5.5"
    case .fable52: "Fable 5.2"
    }
  }

  /// Prices are per million input / output tokens, from Anthropic's price list.
  var summary: String {
    switch self {
    case .opus56:
      """
      Recommended for server work. $4 / $20 per million tokens. Not available to \
      zero-data-retention accounts.
      """
    case .sonnet56: "Faster, half the price of Opus. $2 / $10."
    case .haiku55: "Fastest and cheapest, for quick questions. $0.10 / $0.50."
    case .fable52:
      "Most capable, slower and pricier. $8 / $40. Not available to zero-data-retention accounts."
    }
  }
}

/// The features that call a model, each with its own model setting.
enum AIFeature: String, CaseIterable, Identifiable {
  /// The bar under the terminal that writes a command.
  case commandBar
  /// The ✦ assistant: questions, analysis, running commands with approval.
  case assistant
  /// Multi-host tasks from the Tasks tab.
  case tasks
  /// Judges whether a command the fixed rules don't recognize is read-only.
  case safetyCheck

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .commandBar: "Command bar"
    case .assistant: "Assistant"
    case .tasks: "Tasks"
    case .safetyCheck: "Safety check"
    }
  }

  var detail: String {
    switch self {
    case .commandBar: "Writes a command from your description"
    case .assistant: "The ✦ button: questions and fixes"
    case .tasks: "Multi-host tasks"
    case .safetyCheck: "Approves commands that fit your request"
    }
  }

  /// The model a feature uses until the user picks one.
  var defaultModel: ClaudeModelChoice {
    switch self {
    case .commandBar: .sonnet56
    case .assistant, .tasks: .opus56
    case .safetyCheck: .haiku55
    }
  }

  fileprivate var defaultsKey: String {
    switch self {
    // The assistant keeps the key the single model setting used, so that choice carries over.
    case .assistant: "settings.claudeModel"
    default: "settings.model.\(rawValue)"
    }
  }
}

enum OfflineFallback: String, CaseIterable, Identifiable {
  case onDevice
  case off

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .onDevice: "On-device"
    case .off: "Off"
    }
  }
}

/// How many lines a terminal keeps above the screen.
///
/// tmux sends all of them again whenever a tab reconnects or its width changes, so there's no
/// choice for a lot more.
nonisolated enum ScrollbackLimit: Int, CaseIterable, Identifiable {
  case lines500 = 500
  case lines1000 = 1000
  case lines2000 = 2000
  case lines5000 = 5000

  static let standard = Self.lines500

  var id: Int { rawValue }

  var displayName: String { "\(rawValue.formatted()) lines" }
}

/// User settings, saved in UserDefaults.
///
/// API keys live in the Keychain.
@Observable
final class AppSettings {
  private enum Key {
    static let provider = "settings.provider"
    static let customEndpoint = "settings.customEndpoint"
    static let offlineFallback = "settings.offlineFallback"
    static let autoRunReadOnly = "settings.autoRunReadOnly"
    static let modelSafetyCheck = "settings.modelSafetyCheck"
    static let biometricsForSudo = "settings.biometricsForSudo"
    static let redactSecrets = "settings.redactSecrets"
    static let agentOnProd = "settings.agentOnProd"
    static let confirmTaskHosts = "settings.confirmTaskHosts"
    static let scrollbackLimit = "settings.scrollbackLimit"
  }

  static let apiKeyService = "com.anshulg.tern.apikey"

  @ObservationIgnored private let defaults: UserDefaults

  var provider: LLMProvider { didSet { defaults.set(provider.rawValue, forKey: Key.provider) } }

  var customEndpoint: String { didSet { defaults.set(customEndpoint, forKey: Key.customEndpoint) } }

  /// The Claude model each feature uses.
  private(set) var models: [AIFeature: ClaudeModelChoice] = [:]

  var offlineFallback: OfflineFallback {
    didSet { defaults.set(offlineFallback.rawValue, forKey: Key.offlineFallback) }
  }

  var autoRunReadOnly: Bool {
    didSet { defaults.set(autoRunReadOnly, forKey: Key.autoRunReadOnly) }
  }

  /// Ask the safety-check model about commands the fixed read-only rules don't recognize.
  var modelSafetyCheck: Bool {
    didSet { defaults.set(modelSafetyCheck, forKey: Key.modelSafetyCheck) }
  }

  var biometricsForSudo: Bool {
    didSet { defaults.set(biometricsForSudo, forKey: Key.biometricsForSudo) }
  }

  var redactSecrets: Bool { didSet { defaults.set(redactSecrets, forKey: Key.redactSecrets) } }

  var agentOnProd: Bool { didSet { defaults.set(agentOnProd, forKey: Key.agentOnProd) } }

  /// Show the hosts Claude picked for a task before it starts.
  var confirmTaskHosts: Bool {
    didSet { defaults.set(confirmTaskHosts, forKey: Key.confirmTaskHosts) }
  }

  /// How much scrollback a terminal tab gets with its next shell.
  var scrollbackLimit: ScrollbackLimit {
    didSet { defaults.set(scrollbackLimit.rawValue, forKey: Key.scrollbackLimit) }
  }

  private(set) var providersWithKeys: Set<LLMProvider> = []

  /// Goes up whenever a key is saved or deleted, so a model session built with an old key can tell.
  @ObservationIgnored private(set) var apiKeyRevision = 0

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    provider = LLMProvider(rawValue: defaults.string(forKey: Key.provider) ?? "") ?? .anthropic
    customEndpoint = defaults.string(forKey: Key.customEndpoint) ?? ""
    offlineFallback =
      OfflineFallback(rawValue: defaults.string(forKey: Key.offlineFallback) ?? "") ?? .onDevice
    autoRunReadOnly = defaults.object(forKey: Key.autoRunReadOnly) as? Bool ?? true
    modelSafetyCheck = defaults.object(forKey: Key.modelSafetyCheck) as? Bool ?? true
    biometricsForSudo = defaults.object(forKey: Key.biometricsForSudo) as? Bool ?? true
    redactSecrets = defaults.object(forKey: Key.redactSecrets) as? Bool ?? true
    agentOnProd = defaults.object(forKey: Key.agentOnProd) as? Bool ?? false
    confirmTaskHosts = defaults.object(forKey: Key.confirmTaskHosts) as? Bool ?? false
    scrollbackLimit =
      ScrollbackLimit(rawValue: defaults.integer(forKey: Key.scrollbackLimit)) ?? .standard
    for feature in AIFeature.allCases {
      models[feature] =
        ClaudeModelChoice(savedID: defaults.string(forKey: feature.defaultsKey) ?? "")
        ?? feature.defaultModel
    }
    for provider in LLMProvider.allCases
    where (try? Keychain.get(service: Self.apiKeyService, account: provider.rawValue)) != nil {
      providersWithKeys.insert(provider)
    }
  }

  func model(for feature: AIFeature) -> ClaudeModelChoice {
    models[feature] ?? feature.defaultModel
  }

  func setModel(_ model: ClaudeModelChoice, for feature: AIFeature) {
    models[feature] = model
    defaults.set(model.rawValue, forKey: feature.defaultsKey)
  }

  func hasAPIKey(for provider: LLMProvider) -> Bool {
    providersWithKeys.contains(provider)
  }

  func saveAPIKey(_ key: String, for provider: LLMProvider) throws {
    try Keychain.set(Data(key.utf8), service: Self.apiKeyService, account: provider.rawValue)
    providersWithKeys.insert(provider)
    apiKeyRevision += 1
  }

  func deleteAPIKey(for provider: LLMProvider) throws {
    try Keychain.delete(service: Self.apiKeyService, account: provider.rawValue)
    providersWithKeys.remove(provider)
    apiKeyRevision += 1
  }
}
