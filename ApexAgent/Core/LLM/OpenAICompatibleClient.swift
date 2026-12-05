//
//  OpenAICompatibleClient.swift
//  ApexAgent
//
//  Covers OpenAI, DeepSeek, and any “OpenAI-compatible” endpoint (OpenRouter,
//  Together, Groq, Ollama behind a tunnel, LM Studio, vLLM…). Streaming uses
//  Chat Completions SSE, which every one of these speaks.
//

import Foundation

struct OpenAICompatibleClient: LLMClient {

    let provider: LLMProvider
    private let apiKey: String
    private let baseURL: URL

    init(apiKey: String, baseURL: URL, provider: LLMProvider) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.provider = provider
    }

    private var chatCompletionsURL: URL {
        // Accept both "https://host/v1" and "https://host" styles.
        if baseURL.path.hasSuffix("/chat/completions") { return baseURL }
        if baseURL.path.hasSuffix("/v1") { return baseURL.appendingPathComponent("chat/completions") }
        return baseURL.appendingPathComponent("v1/chat/completions")
    }

    // MARK: - Stream

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let body = makeBody(request, stream: true)

        return AsyncThrowingStream { continuation in
            let task = Task {
                let accumulator = StreamAccumulator()
                var callIndexToID: [Int: String] = [:]
                do {
                    let events = HTTPClient.stream(HTTPRequest(
                        url: chatCompletionsURL,
                        method: .post,
                        headers: headers(),
                        body: body,
                        timeout: 600
                    ))

                    for try await event in events {
                        guard let data = event.data.data(using: .utf8),
                              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            continue
                        }

                        if let error = root["error"] as? [String: Any] {
                            let message = error["message"] as? String ?? "provider error"
                            let status = (error["code"] as? Int) ?? 400
                            throw LLMError.http(status: status, body: message, requestID: nil)
                        }

                        if let usage = root["usage"] as? [String: Any] {
                            let parsed = parseUsage(usage)
                            await accumulator.mergeUsage(parsed)
                            continuation.yield(.usage(parsed))
                        }

                        guard let choices = root["choices"] as? [[String: Any]],
                              let choice = choices.first else { continue }

                        if let finish = choice["finish_reason"] as? String {
                            await accumulator.setFinishReason(Self.mapFinish(finish))
                        }

                        guard let delta = choice["delta"] as? [String: Any] else { continue }

                        // Reasoning models (DeepSeek-R1, o-series, Qwen) stream
                        // chain-of-thought separately.
                        if let reasoning = delta["reasoning_content"] as? String ?? delta["reasoning"] as? String {
                            await accumulator.appendThinking(reasoning)
                            continuation.yield(.thinkingDelta(reasoning))
                        }

                        if let text = delta["content"] as? String, !text.isEmpty {
                            await accumulator.appendText(text)
                            continuation.yield(.textDelta(text))
                        }

                        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                            for call in toolCalls {
                                let index = call["index"] as? Int ?? 0
                                let id = call["id"] as? String ?? callIndexToID[index] ?? "call_\(index)"
                                callIndexToID[index] = id

                                if let function = call["function"] as? [String: Any],
                                   let name = function["name"] as? String, !name.isEmpty {
                                    await accumulator.startTool(id: id, name: name)
                                    continuation.yield(.toolCallStarted(id: id, name: name))
                                }
                                if let function = call["function"] as? [String: Any],
                                   let fragment = function["arguments"] as? String, !fragment.isEmpty {
                                    await accumulator.appendToolArguments(id: id, fragment: fragment)
                                    continuation.yield(.toolCallArgumentsDelta(id: id, fragment: fragment))
                                }
                            }
                        }
                    }

                    let snapshot = await accumulator.snapshot()
                    continuation.yield(.completed(reason: snapshot.reason, usage: snapshot.usage))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Complete

    func complete(_ request: LLMRequest) async throws -> (ChatMessage, TokenUsage) {
        let body = makeBody(request, stream: false)
        return try await RetryPolicy.withRetry {
            let object = try await HTTPClient.sendJSON(HTTPRequest(
                url: chatCompletionsURL,
                method: .post,
                headers: headers(),
                body: body,
                timeout: 300
            ))
            guard let root = object as? [String: Any],
                  let choices = root["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any] else {
                throw LLMError.decoding("missing choices[0].message")
            }

            var blocks: [MessageBlock] = []
            if let content = message["content"] as? String, !content.isEmpty {
                blocks.append(.text(content))
            }
            var calls: [ToolCall] = []
            if let toolCalls = message["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    guard let function = call["function"] as? [String: Any] else { continue }
                    calls.append(ToolCall(
                        id: call["id"] as? String ?? UUID().uuidString,
                        name: function["name"] as? String ?? "",
                        argumentsJSON: function["arguments"] as? String ?? "{}"
                    ))
                }
            }
            let usage = parseUsage(root["usage"] as? [String: Any] ?? [:])
            return (ChatMessage(role: .assistant, blocks: blocks, toolCalls: calls), usage)
        }
    }

    // MARK: - Encoding

    private func headers() -> [String: String] {
        [
            "Authorization": "Bearer \(apiKey)",
            "Content-Type": "application/json",
            "Accept": "text/event-stream"
        ]
    }

    private func makeBody(_ request: LLMRequest, stream: Bool) -> Data? {
        var messages: [[String: Any]] = []
        if !request.system.isEmpty {
            messages.append(["role": "system", "content": request.system])
        }

        for message in request.messages where message.role != .system {
            messages.append(contentsOf: encodeMessage(message))
        }

        var payload: [String: Any] = [
            "model": request.model,
            "messages": messages,
            "temperature": request.temperature,
            "max_tokens": request.maxTokens,
            "stream": stream
        ]

        if stream {
            payload["stream_options"] = ["include_usage": true]
        }

        if !request.tools.isEmpty {
            payload["tools"] = request.tools.map { spec in
                [
                    "type": "function",
                    "function": [
                        "name": spec.name,
                        "description": spec.description,
                        "parameters": spec.parametersDictionary
                    ]
                ] as [String: Any]
            }
            switch request.toolChoice {
            case .some(.none):
                payload["tool_choice"] = "none"
            case .some(.required):
                payload["tool_choice"] = "required"
            case .some(.tool(let name)):
                payload["tool_choice"] = ["type": "function", "function": ["name": name]]
            case .some(.auto), .none:
                payload["tool_choice"] = "auto"
            }
        }

        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// OpenAI represents a multi-part user turn as an array of content parts;
    /// tool results are their own messages (one request can carry many).
    private func encodeMessage(_ message: ChatMessage) -> [[String: Any]] {
        switch message.role {
        case .system:
            return [["role": "system", "content": message.text]]

        case .user:
            var parts: [[String: Any]] = []
            var plainText = ""

            for block in message.blocks {
                switch block {
                case .text(let text):
                    plainText += (plainText.isEmpty ? "" : "\n") + text
                    parts.append(["type": "text", "text": text])
                case .image(let data, let mime):
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(mime);base64,\(data.base64EncodedString())", "detail": "auto"]
                    ])
                case .inlineFile(let data, let mime, let name):
                    if mime.hasPrefix("image/") {
                        parts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(mime);base64,\(data.base64EncodedString())"]
                        ])
                    } else if mime == "application/pdf" {
                        // OpenAI accepts base64 PDFs through the `file` part.
                        parts.append([
                            "type": "file",
                            "file": ["filename": name, "file_data": "data:application/pdf;base64,\(data.base64EncodedString())"]
                        ])
                    } else {
                        let text = "[File: \(name)]\n" + (String(data: data, encoding: .utf8) ?? "<binary>")
                        plainText += "\n" + text
                        parts.append(["type": "text", "text": text])
                    }
                case .providerFile(_, _, let name):
                    parts.append(["type": "text", "text": "[Remote attachment: \(name)]"])
                }
            }

            if parts.count <= 1 || parts.allSatisfy({ $0["type"] as? String == "text" }) {
                return [["role": "user", "content": plainText]]
            }
            return [["role": "user", "content": parts]]

        case .assistant:
            var object: [String: Any] = ["role": "assistant"]
            let text = message.text
            object["content"] = text.isEmpty ? NSNull() : text
            if !message.toolCalls.isEmpty {
                object["tool_calls"] = message.toolCalls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": ["name": call.name, "arguments": call.argumentsJSON]
                    ]
                }
            }
            return [object]

        case .tool:
            return [[
                "role": "tool",
                "tool_call_id": message.toolCallID ?? "",
                "content": message.text.isEmpty ? "{}" : message.text
            ]]
        }
    }

    private func parseUsage(_ usage: [String: Any]) -> TokenUsage {
        let prompt = usage["prompt_tokens"] as? Int ?? 0
        let completion = usage["completion_tokens"] as? Int ?? 0
        let cached = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            ?? usage["cached_tokens"] as? Int
            ?? 0
        return TokenUsage(inputTokens: prompt, outputTokens: completion, cachedInputTokens: cached)
    }

    static func mapFinish(_ reason: String) -> FinishReason {
        switch reason {
        case "stop": return .stop
        case "tool_calls", "function_call": return .toolUse
        case "length": return .maxTokens
        case "content_filter": return .contentFilter
        default: return .unknown
        }
    }
}
