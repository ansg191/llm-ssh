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

/// User settings, saved in UserDefaults. API keys live in the Keychain.
@Observable
final class AppSettings {
    private enum Key {
        static let provider = "settings.provider"
        static let customEndpoint = "settings.customEndpoint"
        static let offlineFallback = "settings.offlineFallback"
        static let autoRunReadOnly = "settings.autoRunReadOnly"
        static let biometricsForSudo = "settings.biometricsForSudo"
        static let redactSecrets = "settings.redactSecrets"
        static let agentOnProd = "settings.agentOnProd"
    }

    static let apiKeyService = "com.anshulg.tern.apikey"

    @ObservationIgnored private let defaults: UserDefaults

    var provider: LLMProvider { didSet { defaults.set(provider.rawValue, forKey: Key.provider) } }
    var customEndpoint: String { didSet { defaults.set(customEndpoint, forKey: Key.customEndpoint) } }
    var offlineFallback: OfflineFallback { didSet { defaults.set(offlineFallback.rawValue, forKey: Key.offlineFallback) } }
    var autoRunReadOnly: Bool { didSet { defaults.set(autoRunReadOnly, forKey: Key.autoRunReadOnly) } }
    var biometricsForSudo: Bool { didSet { defaults.set(biometricsForSudo, forKey: Key.biometricsForSudo) } }
    var redactSecrets: Bool { didSet { defaults.set(redactSecrets, forKey: Key.redactSecrets) } }
    var agentOnProd: Bool { didSet { defaults.set(agentOnProd, forKey: Key.agentOnProd) } }

    private(set) var providersWithKeys: Set<LLMProvider> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        provider = LLMProvider(rawValue: defaults.string(forKey: Key.provider) ?? "") ?? .anthropic
        customEndpoint = defaults.string(forKey: Key.customEndpoint) ?? ""
        offlineFallback = OfflineFallback(rawValue: defaults.string(forKey: Key.offlineFallback) ?? "") ?? .onDevice
        autoRunReadOnly = defaults.object(forKey: Key.autoRunReadOnly) as? Bool ?? true
        biometricsForSudo = defaults.object(forKey: Key.biometricsForSudo) as? Bool ?? true
        redactSecrets = defaults.object(forKey: Key.redactSecrets) as? Bool ?? true
        agentOnProd = defaults.object(forKey: Key.agentOnProd) as? Bool ?? false
        for provider in LLMProvider.allCases
        where (try? Keychain.get(service: Self.apiKeyService, account: provider.rawValue)) != nil {
            providersWithKeys.insert(provider)
        }
    }

    func hasAPIKey(for provider: LLMProvider) -> Bool {
        providersWithKeys.contains(provider)
    }

    func saveAPIKey(_ key: String, for provider: LLMProvider) throws {
        try Keychain.set(Data(key.utf8), service: Self.apiKeyService, account: provider.rawValue)
        providersWithKeys.insert(provider)
    }

    func deleteAPIKey(for provider: LLMProvider) throws {
        try Keychain.delete(service: Self.apiKeyService, account: provider.rawValue)
        providersWithKeys.remove(provider)
    }
}
