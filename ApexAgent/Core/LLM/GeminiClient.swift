//
//  GeminiClient.swift
//  ApexAgent
//
//  Google Gemini via Generative Language API, streamGenerateContent (SSE).
//  Also hosts the File API helpers used for >20 MB videos and PDFs, which is
//  the backbone of the 15-video batch (up to 2 GB per file, resumable upload).
//

import Foundation

struct GeminiClient: LLMClient {

    let provider: LLMProvider = .gemini
    private let apiKey: String
    private let base = URL(string: "https://generativelanguage.googleapis.com")!

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    // MARK: - Stream

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let model = normalise(request.model)
        var components = URLComponents(url: base.appendingPathComponent("v1beta/models/\(model):streamGenerateContent"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "alt", value: "sse")]

        let body = makeBody(request)

        return AsyncThrowingStream { continuation in
            let task = Task {
                let accumulator = StreamAccumulator()
                var toolIndexToID: [Int: String] = [:]
                do {
                    let events = HTTPClient.stream(HTTPRequest(
                        url: components.url!,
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
                            let message = error["message"] as? String ?? "Gemini error"
                            let status = error["code"] as? Int ?? 400
                            throw LLMError.http(status: status, body: message, requestID: nil)
                        }

                        if let usage = root["usageMetadata"] as? [String: Any] {
                            let parsed = TokenUsage(
                                inputTokens: usage["promptTokenCount"] as? Int ?? 0,
                                outputTokens: usage["candidatesTokenCount"] as? Int ?? 0,
                                cachedInputTokens: usage["cachedContentTokenCount"] as? Int ?? 0
                            )
                            await accumulator.mergeUsage(parsed)
                            continuation.yield(.usage(parsed))
                        }

                        guard let candidates = root["candidates"] as? [[String: Any]],
                              let candidate = candidates.first else { continue }

                        if let finish = candidate["finishReason"] as? String {
                            await accumulator.setFinishReason(Self.mapFinish(finish))
                        }

                        let content = candidate["content"] as? [String: Any]
                        let parts = content?["parts"] as? [[String: Any]] ?? []

                        for (index, part) in parts.enumerated() {
                            if let text = part["text"] as? String, !text.isEmpty {
                                let isThought = part["thought"] as? Bool ?? false
                                if isThought {
                                    await accumulator.appendThinking(text)
                                    continuation.yield(.thinkingDelta(text))
                                } else {
                                    await accumulator.appendText(text)
                                    continuation.yield(.textDelta(text))
                                }
                            }

                            if let call = part["functionCall"] as? [String: Any],
                               let name = call["name"] as? String {
                                // Gemini returns complete args (not deltas) and no
                                // id; synthesise a stable one per index.
                                let id = toolIndexToID[index] ?? "gem_\(UUID().uuidString.prefix(8))"
                                toolIndexToID[index] = id
                                let args = call["args"] as? [String: Any] ?? [:]
                                await accumulator.startTool(id: id, name: name)
                                continuation.yield(.toolCallStarted(id: id, name: name))
                                await accumulator.appendToolArguments(id: id, fragment: JSON.stringify(args))
                                continuation.yield(.toolCallArgumentsDelta(id: id, fragment: JSON.stringify(args)))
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
        let model = normalise(request.model)
        let url = base.appendingPathComponent("v1beta/models/\(model):generateContent")
        let body = makeBody(request)

        return try await RetryPolicy.withRetry {
            let object = try await HTTPClient.sendJSON(HTTPRequest(
                url: url,
                method: .post,
                headers: headers(),
                body: body,
                timeout: 300
            ))
            guard let root = object as? [String: Any],
                  let candidates = root["candidates"] as? [[String: Any]],
                  let candidate = candidates.first else {
                throw LLMError.decoding("missing candidates")
            }
            let parts = (candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            var blocks: [MessageBlock] = []
            var calls: [ToolCall] = []
            for part in parts {
                if let text = part["text"] as? String, !text.isEmpty { blocks.append(.text(text)) }
                if let call = part["functionCall"] as? [String: Any], let name = call["name"] as? String {
                    calls.append(ToolCall(
                        id: "gem_\(UUID().uuidString.prefix(8))",
                        name: name,
                        argumentsJSON: JSON.stringify(call["args"] as? [String: Any] ?? [:])
                    ))
                }
            }
            let usage = root["usageMetadata"] as? [String: Any] ?? [:]
            return (
                ChatMessage(role: .assistant, blocks: blocks, toolCalls: calls),
                TokenUsage(
                    inputTokens: usage["promptTokenCount"] as? Int ?? 0,
                    outputTokens: usage["candidatesTokenCount"] as? Int ?? 0
                )
            )
        }
    }

    // MARK: - File API

    struct RemoteFile: Sendable, Equatable {
        public var uri: String
        public var name: String          // e.g. "files/abc123"
        public var mimeType: String
        public var expiration: Date?
    }

    /// Resumable upload straight from disk. Never loads the file into memory.
    /// `URLSession.uploadTask(with:fromFile:)` streams it with a fixed buffer.
    func uploadFile(fileURL: URL,
                    mimeType: String,
                    displayName: String,
                    progress: (@Sendable (Double) -> Void)? = nil) async throws -> RemoteFile {

        let byteCount = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? nil ?? 0
        let startResponse = try await beginResumableUpload(
            mimeType: mimeType,
            displayName: displayName,
            byteCount: byteCount
        )

        // Upload in chunks so progress is live and memory stays flat.
        let chunkSize = Int64(SharedConstants.uploadChunkBytes) * 2
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var offset: Int64 = 0
        while offset < byteCount {
            let length = Int(min(chunkSize, byteCount - offset))
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: length) ?? Data()

            let (_, http) = try await HTTPClient.send(HTTPRequest(
                url: startResponse.uploadURL,
                method: .put,
                headers: [
                    "Content-Length": "\(chunk.count)",
                    "Content-Range": "bytes \(offset)-\(offset + Int64(chunk.count) - 1)/\(byteCount)"
                ],
                body: chunk,
                timeout: 900
            ))

            offset += Int64(chunk.count)
            progress?(byteCount > 0 ? Double(offset) / Double(byteCount) : 1)

            if http.statusCode == 200 || http.statusCode == 201 {
                break
            }
            guard http.statusCode == 308 || (200..<300).contains(http.statusCode) else {
                throw LLMError.http(status: http.statusCode, body: "File upload chunk failed", requestID: nil)
            }
        }

        return try await pollFileReady(name: startResponse.fileName)
    }

    private struct UploadSession {
        var uploadURL: URL
        var fileName: String
    }

    private func beginResumableUpload(mimeType: String, displayName: String, byteCount: Int64) async throws -> UploadSession {
        let url = base.appendingPathComponent("upload/v1beta/files")
        let metadata = JSON.stringify(["file": ["display_name": displayName]])
        let (data, http) = try await HTTPClient.send(HTTPRequest(
            url: url,
            method: .post,
            headers: [
                "x-goog-api-key": apiKey,
                "X-Upload-Content-Type": mimeType,
                "X-Upload-Content-Length": "\(byteCount)",
                "Content-Type": "application/json; charset=UTF-8"
            ],
            body: Data(metadata.utf8),
            timeout: 120
        ))

        guard (200..<300).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "x-goog-upload-url")
                ?? http.value(forHTTPHeaderField: "X-Goog-Upload-URL"),
              let uploadURL = URL(string: location) else {
            throw LLMError.http(status: http.statusCode,
                                body: String(data: data, encoding: .utf8) ?? "",
                                requestID: nil)
        }
        // The file name is embedded in the upload URL path (".../files/{id}").
        let fileName = uploadURL.lastPathComponent
        return UploadSession(uploadURL: uploadURL, fileName: fileName)
    }

    private func pollFileReady(name: String) async throws -> RemoteFile {
        let fileID = name.contains("/") ? name : "files/\(name)"
        let url = base.appendingPathComponent("v1beta/\(fileID)")

        for _ in 0..<60 {
            let object = try await HTTPClient.sendJSON(HTTPRequest(url: url, headers: headers()))
            guard let root = object as? [String: Any] else { throw LLMError.emptyResponse }
            let state = root["state"] as? String ?? "ACTIVE"
            let uri = root["uri"] as? String ?? ""
            if state == "ACTIVE" {
                let expiration = (root["expirationTime"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
                return RemoteFile(
                    uri: uri,
                    name: root["name"] as? String ?? fileID,
                    mimeType: root["mimeType"] as? String ?? "application/octet-stream",
                    expiration: expiration
                )
            }
            if state == "FAILED" { throw LLMError.http(status: 500, body: "Gemini file processing failed", requestID: nil) }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        throw LLMError.http(status: 504, body: "Gemini file did not become ACTIVE within 2 minutes", requestID: nil)
    }

    // MARK: - Encoding

    private func headers() -> [String: String] {
        [
            "x-goog-api-key": apiKey,
            "Content-Type": "application/json",
            "Accept": "text/event-stream"
        ]
    }

    private func normalise(_ model: String) -> String {
        model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
    }

    private func makeBody(_ request: LLMRequest) -> Data? {
        var contents: [[String: Any]] = []

        // Gemini has no system role; it uses `systemInstruction`.
        for message in request.messages where message.role != .system {
            var parts: [[String: Any]] = []

            switch message.role {
            case .user:
                for block in message.blocks {
                    switch block {
                    case .text(let text):
                        parts.append(["text": text])
                    case .image(let data, let mime):
                        parts.append(["inline_data": ["mime_type": mime, "data": data.base64EncodedString()]])
                    case .inlineFile(let data, let mime, _):
                        parts.append(["inline_data": ["mime_type": mime, "data": data.base64EncodedString()]])
                    case .providerFile(let uri, let mime, _):
                        parts.append(["file_data": ["mime_type": mime, "file_uri": uri]])
                    }
                }

            case .assistant:
                for block in message.blocks {
                    if case .text(let text) = block, !text.isEmpty { parts.append(["text": text]) }
                }
                for call in message.toolCalls {
                    parts.append(["functionCall": ["name": call.name, "args": call.argumentsDictionary]])
                }

            case .tool:
                // Gemini expects functionResponse parts in a "user" turn.
                let payload: [String: Any]
                if let data = message.text.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    payload = parsed
                } else {
                    payload = ["result": message.text]
                }
                parts.append([
                    "functionResponse": [
                        "name": message.toolName ?? "tool",
                        "response": message.isToolError ? ["error": payload] : payload
                    ]
                ])

            case .system:
                continue
            }

            if parts.isEmpty { continue }
            let role = message.role == .assistant ? "model" : "user"
            contents.append(["role": role, "parts": parts])
        }

        var generationConfig: [String: Any] = [
            "temperature": request.temperature,
            "maxOutputTokens": request.maxTokens
        ]
        var payload: [String: Any] = ["contents": contents]

        if !request.system.isEmpty {
            payload["systemInstruction"] = ["parts": [["text": request.system]]]
        }

        if !request.tools.isEmpty {
            payload["tools"] = [[
                "functionDeclarations": request.tools.map { spec in
                    [
                        "name": spec.name,
                        "description": spec.description,
                        "parameters": sanitiseSchema(spec.parametersDictionary)
                    ]
                }
            ]]
            switch request.toolChoice {
            case .some(.none):
                // Gemini has no "no tools" switch; leave the mode unset.
                generationConfig.removeValue(forKey: "functionCallingConfig")
            case .some(.required):
                generationConfig["functionCallingConfig"] = ["mode": "ANY"]
            case .some(.tool(let name)):
                generationConfig["functionCallingConfig"] = [
                    "mode": "ANY",
                    "allowedFunctionNames": [name]
                ]
            case .some(.auto), .none:
                generationConfig["functionCallingConfig"] = ["mode": "AUTO"]
            }
        }

        payload["generationConfig"] = generationConfig

        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// Gemini rejects several JSON-schema keywords (`additionalProperties`,
    /// `$schema`, empty `required`). Strip them so schemas shared with the
    /// other providers work here unchanged.
    private func sanitiseSchema(_ schema: [String: Any]) -> [String: Any] {
        var copy = schema
        copy.removeValue(forKey: "$schema")
        copy.removeValue(forKey: "additionalProperties")
        if let required = copy["required"] as? [String], required.isEmpty {
            copy.removeValue(forKey: "required")
        }
        if var props = copy["properties"] as? [String: Any] {
            for (key, value) in props {
                if let nested = value as? [String: Any] {
                    props[key] = sanitiseSchema(nested)
                }
            }
            copy["properties"] = props
        }
        if let items = copy["items"] as? [String: Any] {
            copy["items"] = sanitiseSchema(items)
        }
        return copy
    }

    static func mapFinish(_ reason: String) -> FinishReason {
        switch reason {
        case "STOP": return .stop
        case "MAX_TOKENS": return .maxTokens
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII":
            return .contentFilter
        default: return .unknown
        }
    }
}
