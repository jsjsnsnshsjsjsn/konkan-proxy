//
//  AppSettings.swift
//  ApexAgent
//
//  Non-secret preferences. Secrets live in KeychainManager; everything here is
//  safe in UserDefaults and is @Observable so the whole UI reacts instantly.
//

import Foundation
import SwiftUI
import Observation

/// Observable preference store.
///
/// Deliberately *not* `@MainActor`: the agent loop, model router and tool
/// implementations read these values from background actors on every turn, and
/// hopping to the main actor for a dozen boolean reads per tool call would add
/// latency for no safety benefit. All *mutation* happens from the UI (or from
/// `AppContainer` at launch), and the backing store is `UserDefaults`, which is
/// itself thread-safe. The `@unchecked Sendable` annotation documents that
/// contract.
@Observable
final class AppSettings: @unchecked Sendable {

    static let shared = AppSettings()

    // MARK: - Language & appearance

    /// UI language: English (LTR) or Kurdish Sorani (RTL).
    var appLanguage: AppLanguage {
        didSet { defaults.set(appLanguage.rawValue, forKey: Keys.appLanguage) }
    }

    // MARK: - Model routing

    var provider: LLMProvider {
        didSet { defaults.set(provider.rawValue, forKey: Keys.provider) }
    }
    var planningModel: String {
        didSet { defaults.set(planningModel, forKey: Keys.planningModel) }
    }
    var executionModel: String {
        didSet { defaults.set(executionModel, forKey: Keys.executionModel) }
    }
    var multimodalModel: String {
        didSet { defaults.set(multimodalModel, forKey: Keys.multimodalModel) }
    }
    var summarizerModel: String {
        didSet { defaults.set(summarizerModel, forKey: Keys.summarizerModel) }
    }
    /// When false, one model is used for everything (cheaper, simpler).
    var routerEnabled: Bool {
        didSet { defaults.set(routerEnabled, forKey: Keys.routerEnabled) }
    }
    var temperature: Double {
        didSet { defaults.set(temperature, forKey: Keys.temperature) }
    }

    // MARK: - Agent loop

    var maxIterations: Int {
        didSet { defaults.set(maxIterations, forKey: Keys.maxIterations) }
    }
    var enableStreaming: Bool {
        didSet { defaults.set(enableStreaming, forKey: Keys.enableStreaming) }
    }
    var autoApproveSafeTools: Bool {
        didSet { defaults.set(autoApproveSafeTools, forKey: Keys.autoApproveSafeTools) }
    }
    var memoryEnabled: Bool {
        didSet { defaults.set(memoryEnabled, forKey: Keys.memoryEnabled) }
    }
    var speechEnabled: Bool {
        didSet { defaults.set(speechEnabled, forKey: Keys.speechEnabled) }
    }

    // MARK: - Backend preference

    /// Prefer the self-hosted FastAPI backend for tools when a URL is set.
    var preferSelfHostedBackend: Bool {
        didSet { defaults.set(preferSelfHostedBackend, forKey: Keys.preferBackend) }
    }

    // MARK: - Budget

    var monthlyBudgetUSD: Double {
        didSet { defaults.set(monthlyBudgetUSD, forKey: Keys.monthlyBudget) }
    }
    var confirmBeforeExpensiveRuns: Bool {
        didSet { defaults.set(confirmBeforeExpensiveRuns, forKey: Keys.confirmExpensive) }
    }

    // MARK: - Init

    private let defaults: UserDefaults

    private enum Keys {
        static let appLanguage = "settings.appLanguage"
        static let provider = "settings.provider"
        static let planningModel = "settings.planningModel"
        static let executionModel = "settings.executionModel"
        static let multimodalModel = "settings.multimodalModel"
        static let summarizerModel = "settings.summarizerModel"
        static let routerEnabled = "settings.routerEnabled"
        static let temperature = "settings.temperature"
        static let maxIterations = "settings.maxIterations"
        static let enableStreaming = "settings.enableStreaming"
        static let autoApproveSafeTools = "settings.autoApproveSafeTools"
        static let memoryEnabled = "settings.memoryEnabled"
        static let speechEnabled = "settings.speechEnabled"
        static let preferBackend = "settings.preferBackend"
        static let monthlyBudget = "settings.monthlyBudget"
        static let confirmExpensive = "settings.confirmExpensive"
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedProvider = defaults.string(forKey: Keys.provider)
            .flatMap(LLMProvider.init(rawValue:)) ?? .anthropic

        appLanguage = AppLanguage(rawValue: defaults.string(forKey: Keys.appLanguage) ?? "") ?? .kurdish
        provider = storedProvider
        planningModel = defaults.string(forKey: Keys.planningModel) ?? storedProvider.defaultPlanningModel
        executionModel = defaults.string(forKey: Keys.executionModel) ?? storedProvider.defaultExecutionModel
        multimodalModel = defaults.string(forKey: Keys.multimodalModel) ?? storedProvider.defaultMultimodalModel
        summarizerModel = defaults.string(forKey: Keys.summarizerModel) ?? storedProvider.defaultSummarizerModel
        routerEnabled = defaults.object(forKey: Keys.routerEnabled) as? Bool ?? true
        temperature = defaults.object(forKey: Keys.temperature) as? Double ?? 0.4
        maxIterations = defaults.object(forKey: Keys.maxIterations) as? Int ?? 18
        enableStreaming = defaults.object(forKey: Keys.enableStreaming) as? Bool ?? true
        autoApproveSafeTools = defaults.object(forKey: Keys.autoApproveSafeTools) as? Bool ?? true
        memoryEnabled = defaults.object(forKey: Keys.memoryEnabled) as? Bool ?? true
        speechEnabled = defaults.object(forKey: Keys.speechEnabled) as? Bool ?? false
        preferSelfHostedBackend = defaults.object(forKey: Keys.preferBackend) as? Bool ?? true
        monthlyBudgetUSD = defaults.object(forKey: Keys.monthlyBudget) as? Double ?? 25
        confirmBeforeExpensiveRuns = defaults.object(forKey: Keys.confirmExpensive) as? Bool ?? true
    }

    // MARK: - Derived

    var layoutDirection: LayoutDirection {
        appLanguage.isRTL ? .rightToLeft : .leftToRight
    }

    var locale: Locale {
        Locale(identifier: appLanguage.localeIdentifier)
    }

    /// Model actually used for a given role, honouring the router toggle.
    func model(for role: AgentModelRole) -> String {
        guard routerEnabled else { return executionModel }
        switch role {
        case .planning:     return planningModel
        case .execution:    return executionModel
        case .multimodal:   return multimodalModel
        case .summarization: return summarizerModel
        }
    }

    /// Applies a provider switch, resetting models to that provider's defaults.
    func applyProviderDefaults(_ newProvider: LLMProvider) {
        provider = newProvider
        planningModel = newProvider.defaultPlanningModel
        executionModel = newProvider.defaultExecutionModel
        multimodalModel = newProvider.defaultMultimodalModel
        summarizerModel = newProvider.defaultSummarizerModel
    }
}

// MARK: - Enums

enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case english = "en"
    case kurdish = "ckb"

    var id: String { rawValue }

    var isRTL: Bool { self == .kurdish }

    var localeIdentifier: String {
        switch self {
        case .english: return "en"
        case .kurdish: return "ckb-IQ"
        }
    }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .kurdish: return "کوردی (سۆرانی)"
        }
    }

    var layoutDirection: LayoutDirection { isRTL ? .rightToLeft : .leftToRight }
}

enum LLMProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case anthropic
    case openAI
    case gemini
    case deepseek
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic Claude"
        case .openAI:    return "OpenAI"
        case .gemini:    return "Google Gemini"
        case .deepseek:  return "DeepSeek"
        case .custom:    return "Custom (OpenAI-compatible)"
        }
    }

    var shortName: String {
        switch self {
        case .anthropic: return "Claude"
        case .openAI:    return "GPT"
        case .gemini:    return "Gemini"
        case .deepseek:  return "DeepSeek"
        case .custom:    return "Custom"
        }
    }

    var secretKey: SecretKey {
        switch self {
        case .anthropic: return .anthropic
        case .openAI:    return .openAI
        case .gemini:    return .gemini
        case .deepseek:  return .deepseek
        case .custom:    return .customLLM
        }
    }

    var supportsNativePDF: Bool { self == .anthropic || self == .gemini || self == .openAI }

    var supportsVideoInline: Bool { self == .gemini }

    // Sensible 2026-era defaults; every one is editable in Settings.
    var defaultPlanningModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-5"
        case .openAI:    return "gpt-5"
        case .gemini:    return "gemini-2.5-pro"
        case .deepseek:  return "deepseek-reasoner"
        case .custom:    return "custom-model"
        }
    }

    var defaultExecutionModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-5"
        case .openAI:    return "gpt-5-mini"
        case .gemini:    return "gemini-2.5-flash"
        case .deepseek:  return "deepseek-chat"
        case .custom:    return "custom-model"
        }
    }

    var defaultMultimodalModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-5"
        case .openAI:    return "gpt-5"
        case .gemini:    return "gemini-2.5-flash"
        case .deepseek:  return "deepseek-chat"
        case .custom:    return "custom-model"
        }
    }

    var defaultSummarizerModel: String {
        switch self {
        case .anthropic: return "claude-haiku-4-5"
        case .openAI:    return "gpt-5-mini"
        case .gemini:    return "gemini-2.5-flash-lite"
        case .deepseek:  return "deepseek-chat"
        case .custom:    return "custom-model"
        }
    }

    /// Ordered fallbacks used when a chosen model is rejected by the API.
    var knownModelIDs: [String] {
        switch self {
        case .anthropic:
            return ["claude-sonnet-4-5", "claude-opus-4-1", "claude-haiku-4-5",
                    "claude-3-7-sonnet-latest", "claude-3-5-sonnet-latest", "claude-3-5-haiku-latest"]
        case .openAI:
            return ["gpt-5", "gpt-5-mini", "gpt-4.1", "gpt-4.1-mini", "gpt-4o", "gpt-4o-mini"]
        case .gemini:
            return ["gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.0-flash"]
        case .deepseek:
            return ["deepseek-chat", "deepseek-reasoner"]
        case .custom:
            return ["custom-model"]
        }
    }
}

enum AgentModelRole: String, Sendable {
    case planning, execution, multimodal, summarization
}
