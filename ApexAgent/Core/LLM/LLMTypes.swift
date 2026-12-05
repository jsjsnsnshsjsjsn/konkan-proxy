//
//  LLMTypes.swift
//  ApexAgent
//
//  Provider-agnostic conversation model. Every vendor client converts to/from
//  these types; the agent loop and UI only ever see these.
//

import Foundation

// MARK: - Roles

public enum ChatRole: String, Codable, Sendable {
    case system, user, assistant, tool
}

// MARK: - Blocks

/// A piece of message content. Media is either inline (already downscaled to
/// stay under provider limits) or referenced by a provider-hosted file URI
/// (Gemini File API), which is how 2 GB videos reach the model without ever
/// entering RAM.
public enum MessageBlock: Sendable, Equatable {
    case text(String)
    /// Downscaled JPEG/PNG payload; callers keep these under ~1.5 MB.
    case image(Data, mimeType: String)
    /// Small documents (PDF, txt, csv) inlined; larger ones use `.providerFile`.
    case inlineFile(Data, mimeType: String, name: String)
    /// Reference to a file already uploaded to the provider (Gemini File API).
    case providerFile(uri: String, mimeType: String, name: String)

    public static func == (lhs: MessageBlock, rhs: MessageBlock) -> Bool {
        switch (lhs, rhs) {
        case let (.text(a), .text(b)): return a == b
        case let (.image(a, am), .image(b, bm)): return am == bm && a.count == b.count && a.hashValue == b.hashValue
        case let (.inlineFile(a, am, an), .inlineFile(b, bm, bn)): return am == bm && an == bn && a.hashValue == b.hashValue
        case let (.providerFile(a, am, an), .providerFile(b, bm, bn)): return a == b && am == bm && an == bn
        default: return false
        }
    }

    var approximateText: String {
        switch self {
        case .text(let value): return value
        case .image: return "[image]"
        case .inlineFile(_, _, let name): return "[file: \(name)]"
        case .providerFile(_, _, let name): return "[file: \(name)]"
        }
    }
}

// MARK: - Messages

public struct ChatMessage: Sendable, Identifiable, Equatable {
    public var id: String
    public var role: ChatRole
    public var blocks: [MessageBlock]
    /// Tool calls requested by the assistant in this turn.
    public var toolCalls: [ToolCall]
    /// Set when role == .tool: which call this result belongs to.
    public var toolCallID: String?
    /// Set when role == .tool: the tool name (Gemini needs it).
    public var toolName: String?
    /// True when a tool result represents a failure. Providers format it
    /// differently from a success block.
    public var isToolError: Bool

    public init(id: String = UUID().uuidString,
                role: ChatRole,
                blocks: [MessageBlock] = [],
                toolCalls: [ToolCall] = [],
                toolCallID: String? = nil,
                toolName: String? = nil,
                isToolError: Bool = false) {
        self.id = id
        self.role = role
        self.blocks = blocks
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.isToolError = isToolError
    }

    public var text: String {
        blocks.compactMap { block -> String? in
            if case .text(let value) = block { return value }
            return nil
        }.joined()
    }

    public static func system(_ text: String) -> ChatMessage {
        ChatMessage(role: .system, blocks: [.text(text)])
    }

    public static func user(_ text: String) -> ChatMessage {
        ChatMessage(role: .user, blocks: [.text(text)])
    }

    public static func assistant(_ text: String) -> ChatMessage {
        ChatMessage(role: .assistant, blocks: [.text(text)])
    }
}

// MARK: - Tool contracts

public struct ToolCall: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Raw JSON object string, e.g. {"url":"https://…"}. Not validated here.
    public var argumentsJSON: String

    public init(id: String = "call_" + UUID().uuidString.prefix(8), name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public var argumentsDictionary: [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        guard let data = argumentsJSON.data(using: .utf8) else {
            throw LLMError.invalidToolArguments(tool: name)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.invalidToolArguments(tool: name)
        }
    }
}

/// JSON-schema description of a callable tool, in the vendor-neutral shape the
/// agent uses and the backend mirrors (see backend/tools.py).
public struct ToolSpec: Sendable, Identifiable, Equatable {
    public let name: String
    public let description: String
    /// JSON schema object serialised as a string.
    public let parametersJSON: String

    public var id: String { name }

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }

    public var parametersDictionary: [String: Any] {
        guard let data = parametersJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [:]]
        }
        return object
    }
}

// MARK: - Usage & finish

public struct TokenUsage: Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int
    /// Tokens served from provider prompt cache (Anthropic/OpenAI), billed lower.
    public var cachedInputTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens
        )
    }

    public var total: Int { inputTokens + outputTokens }
}

public enum FinishReason: String, Sendable {
    case stop, toolUse, maxTokens, contentFilter, error, unknown
}

// MARK: - Stream events

public enum LLMStreamEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolCallStarted(id: String, name: String)
    case toolCallArgumentsDelta(id: String, fragment: String)
    case usage(TokenUsage)
    case completed(reason: FinishReason, usage: TokenUsage)
}

// MARK: - Request

public struct LLMRequest: Sendable {
    public var model: String
    public var system: String
    public var messages: [ChatMessage]
    public var tools: [ToolSpec]
    public var temperature: Double
    public var maxTokens: Int
    public var stream: Bool
    /// Ask the model to use a tool. nil = auto. Used by the planner phase.
    public var toolChoice: ToolChoice?

    public init(model: String,
                system: String,
                messages: [ChatMessage],
                tools: [ToolSpec] = [],
                temperature: Double = 0.4,
                maxTokens: Int = 8_192,
                stream: Bool = true,
                toolChoice: ToolChoice? = nil) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stream = stream
        self.toolChoice = toolChoice
    }
}

public enum ToolChoice: Sendable {
    case auto
    case none
    case required
    case tool(String)
}

// MARK: - Errors

public enum LLMError: LocalizedError, Sendable {
    case missingAPIKey(provider: String)
    case invalidBaseURL
    case http(status: Int, body: String, requestID: String?)
    case rateLimited(retryAfter: TimeInterval?)
    case contextOverflow
    case modelUnavailable(model: String)
    case decoding(String)
    case invalidToolArguments(tool: String)
    case cancelled
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "No API key configured for \(provider). Open Settings → Providers and add your key (BYOK)."
        case .invalidBaseURL:
            return "The custom base URL is not a valid https URL."
        case .http(let status, let body, let requestID):
            let trimmed = body.count > 600 ? String(body.prefix(600)) + "…" : body
            let id = requestID.map { " (request \($0))" } ?? ""
            return "Provider returned HTTP \(status)\(id): \(trimmed)"
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "Rate limited. Retry in \(Int(retryAfter.rounded()))s."
            }
            return "Rate limited by the provider. Backing off…"
        case .contextOverflow:
            return "The conversation exceeded the model's context window. Compress or start a new chat."
        case .modelUnavailable(let model):
            return "Model “\(model)” is not available on this key. Pick another in Settings → Model Router."
        case .decoding(let detail):
            return "Could not decode the provider response: \(detail)"
        case .invalidToolArguments(let tool):
            return "The model produced invalid JSON arguments for \(tool)."
        case .cancelled:
            return "Cancelled."
        case .emptyResponse:
            return "The provider returned an empty response."
        }
    }

    /// Whether the agent loop may retry with a different model.
    public var suggestsModelFallback: Bool {
        if case .modelUnavailable = self { return true }
        if case .http(let status, _, _) = self { return status == 400 || status == 404 }
        return false
    }

    public var isRetryable: Bool {
        switch self {
        case .rateLimited: return true
        case .http(let status, _, _): return status >= 500 || status == 429
        default: return false
        }
    }
}
