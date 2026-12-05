//
//  KeychainManager.swift
//  ApexAgent
//
//  All secrets live in the iOS Keychain, never in UserDefaults and never in
//  SwiftData. Items are stored with `kSecAttrAccessibleAfterFirstUnlock` so a
//  background URLSession task can read them while the device is locked — but
//  they are still device-encrypted and excluded from iCloud Keychain sync.
//
//  Storage layout:
//    service = "com.apexagent.secrets"
//    account = SecretKey.rawValue
//

import Foundation
import Security

// MARK: - Keys

/// Every secret the app understands. Adding a provider = adding a case.
enum SecretKey: String, CaseIterable, Codable, Sendable {

    // LLM providers
    case openAI = "llm.openai"
    case anthropic = "llm.anthropic"
    case gemini = "llm.gemini"
    case deepseek = "llm.deepseek"
    case customLLM = "llm.custom"
    case customLLMBaseURL = "llm.custom.baseurl"

    // Tool providers
    case githubPAT = "tool.github.pat"
    case tavily = "tool.search.tavily"
    case serper = "tool.search.serper"
    case exa = "tool.search.exa"
    case e2b = "tool.sandbox.e2b"
    case browserbaseKey = "tool.browser.browserbase"
    case browserbaseProject = "tool.browser.browserbase.project"
    case selfHostedBaseURL = "tool.selfhosted.baseurl"
    case selfHostedToken = "tool.selfhosted.token"

    var displayName: String {
        switch self {
        case .openAI: return "OpenAI API Key"
        case .anthropic: return "Anthropic API Key"
        case .gemini: return "Google Gemini API Key"
        case .deepseek: return "DeepSeek API Key"
        case .customLLM: return "Custom LLM API Key"
        case .customLLMBaseURL: return "Custom LLM Base URL"
        case .githubPAT: return "GitHub Personal Access Token"
        case .tavily: return "Tavily API Key"
        case .serper: return "Serper API Key"
        case .exa: return "Exa API Key"
        case .e2b: return "E2B Sandbox API Key"
        case .browserbaseKey: return "Browserbase API Key"
        case .browserbaseProject: return "Browserbase Project ID"
        case .selfHostedBaseURL: return "Self-Hosted Backend URL"
        case .selfHostedToken: return "Self-Hosted Backend Token"
        }
    }

    var isURLField: Bool {
        switch self {
        case .customLLMBaseURL, .selfHostedBaseURL: return true
        default: return false
        }
    }
}

// MARK: - Manager

/// Thread-safe, actor-isolated Keychain wrapper.
///
/// Reads are cached in memory after first access so the agent loop (which may
/// hit dozens of keys per turn) never pays a SecItemCopyMatching round-trip.
actor KeychainManager {

    static let shared = KeychainManager()

    private let service = "com.apexagent.secrets"
    private var cache: [SecretKey: String] = [:]

    private init() {}

    // MARK: CRUD

    @discardableResult
    func set(_ value: String?, for key: SecretKey) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !trimmed.isEmpty else {
            removeFromCache(key)
            return delete(key)
        }

        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { return false }
        } else if status != errSecSuccess {
            return false
        }

        cache[key] = trimmed
        return true
    }

    func value(for key: SecretKey) -> String? {
        if let cached = cache[key] { return cached }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        cache[key] = string
        return string
    }

    func hasValue(for key: SecretKey) -> Bool {
        guard let value = value(for: key) else { return false }
        return !value.isEmpty
    }

    /// Non-secret presence snapshot used by the Settings screen. Never returns
    /// the actual secret material, only whether it exists and a masked hint.
    func maskedValue(for key: SecretKey) -> String? {
        guard let value = value(for: key), !value.isEmpty else { return nil }
        if key.isURLField { return value }
        if value.count <= 8 { return String(repeating: "•", count: 8) }
        return "\(value.prefix(4))••••••••\(value.suffix(4))"
    }

    @discardableResult
    func delete(_ key: SecretKey) -> Bool {
        removeFromCache(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Wipes every secret. Used by "Reset ApexAgent" in Settings.
    func wipeAll() {
        for key in SecretKey.allCases { _ = delete(key) }
        cache.removeAll()
    }

    // MARK: Cache

    private func removeFromCache(_ key: SecretKey) { cache[key] = nil }

    private func put(_ value: String, for key: SecretKey) { cache[key] = value }

    /// Warm the cache for the keys a typical agent turn needs.
    func prewarm(_ keys: [SecretKey]) async {
        for key in keys { _ = value(for: key) }
    }
}
