//
//  LLMClient.swift
//  ApexAgent
//
//  Provider abstraction. One protocol, three native implementations (no SDKs,
//  so the app stays dependency-free and App-Store-safe).
//

import Foundation

public protocol LLMClient: Sendable {
    var provider: LLMProvider { get }
    /// Streams a turn. Implementations must emit `.toolCallStarted` before the
    /// first `.toolCallArgumentsDelta` for that call, and `.completed` exactly
    /// once at the end.
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    /// Non-streaming call used by the summarizer and the cost estimator probe.
    func complete(_ request: LLMRequest) async throws -> (ChatMessage, TokenUsage)
}

public enum LLMClientFactory {

    public static func make(provider: LLMProvider, secrets: KeychainManager) async throws -> LLMClient {
        switch provider {
        case .anthropic:
            guard let key = await secrets.value(for: .anthropic), !key.isEmpty else {
                throw LLMError.missingAPIKey(provider: "Anthropic")
            }
            return AnthropicClient(apiKey: key)

        case .openAI:
            guard let key = await secrets.value(for: .openAI), !key.isEmpty else {
                throw LLMError.missingAPIKey(provider: "OpenAI")
            }
            return OpenAICompatibleClient(
                apiKey: key,
                baseURL: URL(string: "https://api.openai.com/v1")!,
                provider: .openAI
            )

        case .deepseek:
            guard let key = await secrets.value(for: .deepseek), !key.isEmpty else {
                throw LLMError.missingAPIKey(provider: "DeepSeek")
            }
            return OpenAICompatibleClient(
                apiKey: key,
                baseURL: URL(string: "https://api.deepseek.com/v1")!,
                provider: .deepseek
            )

        case .gemini:
            guard let key = await secrets.value(for: .gemini), !key.isEmpty else {
                throw LLMError.missingAPIKey(provider: "Google Gemini")
            }
            return GeminiClient(apiKey: key)

        case .custom:
            guard let key = await secrets.value(for: .customLLM), !key.isEmpty else {
                throw LLMError.missingAPIKey(provider: "your custom endpoint")
            }
            guard let raw = await secrets.value(for: .customLLMBaseURL),
                  let url = URL(string: raw),
                  url.scheme == "https" else {
                throw LLMError.invalidBaseURL
            }
            return OpenAICompatibleClient(apiKey: key, baseURL: url, provider: .custom)
        }
    }
}

// MARK: - Shared accumulator

/// Collects streamed deltas into a final assistant message + usage. Every
/// provider client funnels through this so the agent loop sees identical
/// semantics regardless of vendor quirks.
actor StreamAccumulator {
    private var text = ""
    private var thinking = ""
    private var toolCalls: [String: (name: String, args: String, order: Int)] = [:]
    private var order = 0
    private var usage = TokenUsage()
    private var finishReason: FinishReason = .unknown

    func appendText(_ delta: String) { text += delta }
    func appendThinking(_ delta: String) { thinking += delta }

    func startTool(id: String, name: String) {
        if toolCalls[id] == nil {
            order += 1
            toolCalls[id] = (name, "", order)
        }
    }

    func appendToolArguments(id: String, fragment: String) {
        if var existing = toolCalls[id] {
            existing.args += fragment
            toolCalls[id] = existing
        } else {
            order += 1
            toolCalls[id] = ("", fragment, order)
        }
    }

    func mergeUsage(_ new: TokenUsage) {
        usage.inputTokens = max(usage.inputTokens, new.inputTokens)
        usage.outputTokens = max(usage.outputTokens, new.outputTokens)
        usage.cachedInputTokens = max(usage.cachedInputTokens, new.cachedInputTokens)
    }

    func setFinishReason(_ reason: FinishReason) { finishReason = reason }

    func snapshot() -> (message: ChatMessage, usage: TokenUsage, reason: FinishReason) {
        var blocks: [MessageBlock] = []
        if !text.isEmpty { blocks.append(.text(text)) }

        let calls = toolCalls
            .sorted { $0.value.order < $1.value.order }
            .map { id, value in
                ToolCall(id: id,
                         name: value.name,
                         argumentsJSON: value.args.isEmpty ? "{}" : value.args)
            }

        let reason = toolCalls.isEmpty ? finishReason : .toolUse
        let message = ChatMessage(role: .assistant, blocks: blocks, toolCalls: calls)
        return (message, usage, reason)
    }
}

// MARK: - Retry helper

enum RetryPolicy {
    /// Exponential backoff with jitter, capped. Retries only idempotent-safe
    /// failures (429 / 5xx), never user-driven tool failures.
    static func withRetry<T>(
        attempts: Int = 3,
        baseDelay: TimeInterval = 1.2,
        operation: () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 0..<attempts {
            do {
                return try await operation()
            } catch let error as LLMError where !error.isRetryable {
                throw error
            } catch is CancellationError {
                throw LLMError.cancelled
            } catch {
                lastError = error
                guard attempt < attempts - 1 else { break }
                let jitter = Double.random(in: 0...0.4)
                let delay = baseDelay * pow(2, Double(attempt)) + jitter
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw lastError ?? LLMError.emptyResponse
    }
}
