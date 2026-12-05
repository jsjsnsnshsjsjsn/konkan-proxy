//
//  AnthropicClient.swift
//  ApexAgent
//
//  Anthropic Messages API, streaming via SSE.
//  Docs shape: POST /v1/messages  { model, system, messages, tools, stream }
//

import Foundation

struct AnthropicClient: LLMClient {

    let provider: LLMProvider = .anthropic
    private let apiKey: String
    private let baseURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private let apiVersion = "2023-06-01"

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    // MARK: - Stream

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let body = makeBody(request, stream: true)

        return AsyncThrowingStream { continuation in
            let task = Task {
                let accumulator = StreamAccumulator()
                var indexToToolID: [Int: String] = [:]
                do {
                    let events = HTTPClient.stream(HTTPRequest(
                        url: baseURL,
                        method: .post,
                        headers: headers(),
                        body: body,
                        timeout: 600
                    ))

                    for try await event in events {
                        guard let data = event.data.data(using: .utf8),
                              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            continue
                        }

                        let type = json["type"] as? String ?? event.event ?? ""

                        switch type {
                        case "message_start":
                            if let message = json["message"] as? [String: Any],
                               let usage = message["usage"] as? [String: Any] {
                                let input = usage["input_tokens"] as? Int ?? 0
                                let cached = usage["cache_read_input_tokens"] as? Int ?? 0
                                await accumulator.mergeUsage(TokenUsage(inputTokens: input, cachedInputTokens: cached))
                                continuation.yield(.usage(TokenUsage(inputTokens: input, cachedInputTokens: cached)))
                            }

                        case "content_block_start":
                            if let block = json["content_block"] as? [String: Any],
                               block["type"] as? String == "tool_use",
                               let id = block["id"] as? String,
                               let name = block["name"] as? String {
                                if let index = json["index"] as? Int { indexToToolID[index] = id }
                                await accumulator.startTool(id: id, name: name)
                                continuation.yield(.toolCallStarted(id: id, name: name))
                            }

                        case "content_block_delta":
                            guard let delta = json["delta"] as? [String: Any] else { break }
                            switch delta["type"] as? String {
                            case "text_delta":
                                if let text = delta["text"] as? String {
                                    await accumulator.appendText(text)
                                    continuation.yield(.textDelta(text))
                                }
                            case "thinking_delta":
                                if let thinking = delta["thinking"] as? String {
                                    await accumulator.appendThinking(thinking)
                                    continuation.yield(.thinkingDelta(thinking))
                                }
                            case "input_json_delta":
                                if let fragment = delta["partial_json"] as? String,
                                   let index = json["index"] as? Int {
                                    // Anthropic streams tool args against a content-block
                                    // index; map it back to the real tool_use id.
                                    let id = indexToToolID[index] ?? "tool_\(index)"
                                    indexToToolID[index] = id
                                    await accumulator.appendToolArguments(id: id, fragment: fragment)
                                    continuation.yield(.toolCallArgumentsDelta(id: id, fragment: fragment))
                                }
                            default: break
                            }

                        case "message_delta":
                            if let usage = json["usage"] as? [String: Any],
                               let output = usage["output_tokens"] as? Int {
                                await accumulator.mergeUsage(TokenUsage(outputTokens: output))
                            }
                            if let delta = json["delta"] as? [String: Any],
                               let stop = delta["stop_reason"] as? String {
                                await accumulator.setFinishReason(Self.mapStopReason(stop))
                            }

                        case "message_stop":
                            let snapshot = await accumulator.snapshot()
                            continuation.yield(.completed(reason: snapshot.reason, usage: snapshot.usage))
                            continuation.finish()
                            return

                        case "error":
                            let message = (json["error"] as? [String: Any])?["message"] as? String ?? "stream error"
                            throw LLMError.http(status: 500, body: message, requestID: nil)

                        case "ping":
                            continue

                        default:
                            continue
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
                url: baseURL,
                method: .post,
                headers: headers(),
                body: body,
                timeout: 300
            ))
            guard let root = object as? [String: Any],
                  let content = root["content"] as? [[String: Any]] else {
                throw LLMError.decoding("missing content array")
            }

            var blocks: [MessageBlock] = []
            var calls: [ToolCall] = []
            for item in content {
                switch item["type"] as? String {
                case "text":
                    if let text = item["text"] as? String { blocks.append(.text(text)) }
                case "tool_use":
                    let id = item["id"] as? String ?? UUID().uuidString
                    let name = item["name"] as? String ?? ""
                    let input = item["input"] as? [String: Any] ?? [:]
                    calls.append(ToolCall(id: id, name: name, argumentsJSON: JSON.stringify(input)))
                default: break
                }
            }

            let usage = parseUsage(root["usage"] as? [String: Any])
            return (ChatMessage(role: .assistant, blocks: blocks, toolCalls: calls), usage)
        }
    }

    // MARK: - Request building

    private func headers() -> [String: String] {
        [
            "x-api-key": apiKey,
            "anthropic-version": apiVersion,
            "content-type": "application/json",
            "anthropic-beta": "pdfs-2024-09-25,files-api-2025-04-14"
        ]
    }

    private func makeBody(_ request: LLMRequest, stream: Bool) -> Data? {
        var payload: [String: Any] = [
            "model": request.model,
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "messages": request.messages.filter { $0.role != .system }.map(encodeMessage),
            "stream": stream
        ]
        if !request.tools.isEmpty {
            payload["tools"] = request.tools.map(Self.encodeTool)
            // Optional<ToolChoice>: unwrap first, otherwise `case .none` binds
            // to the *optional* and the enum's `.none` case is never matched.
            switch request.toolChoice {
            case .some(.none):
                payload["tool_choice"] = ["type": "none"]
            case .some(.required):
                payload["tool_choice"] = ["type": "any"]
            case .some(.tool(let name)):
                payload["tool_choice"] = ["type": "tool", "name": name]
            case .some(.auto), .none:
                break
            }
        }
        // Prompt caching on the system prefix: long workspaces become cheap.
        payload["system"] = addCacheControl(to: request.system)
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// Prompt caching: mark the system prompt as cacheable so long workspaces
    /// cost a fraction on every subsequent turn.
    private func addCacheControl(to system: String) -> Any {
        guard !system.isEmpty else { return "" }
        return [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]]
    }

    private func encodeMessage(_ message: ChatMessage) -> [String: Any] {
        var content: [[String: Any]] = []

        switch message.role {
        case .user:
            for block in message.blocks {
                switch block {
                case .text(let text):
                    content.append(["type": "text", "text": text])
                case .image(let data, let mime):
                    content.append([
                        "type": "image",
                        "source": ["type": "base64", "media_type": mime, "data": data.base64EncodedString()]
                    ])
                case .inlineFile(let data, let mime, let name):
                    if mime == "application/pdf" {
                        content.append([
                            "type": "document",
                            "title": name,
                            "source": ["type": "base64", "media_type": "application/pdf", "data": data.base64EncodedString()]
                        ])
                    } else {
                        content.append(["type": "text", "text": "[Attachment: \(name)]\n\(Self.decodedText(data))"])
                    }
                case .providerFile(_, _, let name):
                    content.append(["type": "text", "text": "[Remote attachment: \(name)]"])
                }
            }

        case .assistant:
            for block in message.blocks {
                if case .text(let text) = block, !text.isEmpty {
                    content.append(["type": "text", "text": text])
                }
            }
            for call in message.toolCalls {
                content.append([
                    "type": "tool_use",
                    "id": call.id,
                    "name": call.name,
                    "input": call.argumentsDictionary
                ])
            }
            if content.isEmpty { content.append(["type": "text", "text": "…"]) }

        case .tool:
            // Anthropic wants every tool_result in a single user turn; the
            // agent loop already batches results, so one block here is correct.
            let text = message.text
            content.append([
                "type": "tool_result",
                "tool_use_id": message.toolCallID ?? "",
                "content": text.isEmpty ? "{}" : text,
                "is_error": message.isToolError
            ])

        case .system:
            break
        }

        return ["role": message.role == .assistant ? "assistant" : "user", "content": content]
    }

    static func encodeTool(_ spec: ToolSpec) -> [String: Any] {
        ["name": spec.name, "description": spec.description, "input_schema": spec.parametersDictionary]
    }

    private func parseUsage(_ usage: [String: Any]?) -> TokenUsage {
        guard let usage else { return TokenUsage() }
        return TokenUsage(
            inputTokens: usage["input_tokens"] as? Int ?? 0,
            outputTokens: usage["output_tokens"] as? Int ?? 0,
            cachedInputTokens: usage["cache_read_input_tokens"] as? Int ?? 0
        )
    }

    static func mapStopReason(_ reason: String) -> FinishReason {
        switch reason {
        case "end_turn": return .stop
        case "tool_use": return .toolUse
        case "max_tokens": return .maxTokens
        case "stop_sequence": return .stop
        case "refusal": return .contentFilter
        default: return .unknown
        }
    }

    static func decodedText(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? "<binary \(data.count) bytes>"
    }
}
