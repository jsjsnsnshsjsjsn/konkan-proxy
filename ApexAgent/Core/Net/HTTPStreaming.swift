//
//  HTTPStreaming.swift
//  ApexAgent
//
//  Minimal SSE client + resilient JSON POST helper built on URLSession.
//  Streaming uses `bytes(for:)` so tokens surface with sub-second latency while
//  keeping peak memory flat.
//

import Foundation

// MARK: - SSE parser

/// Incremental Server-Sent-Events parser. Feed it raw chunks, receive events.
struct SSEParser {
    struct Event {
        var event: String?
        var data: String
        var id: String?
    }

    private var buffer = Data()

    mutating func consume(_ chunk: Data) -> [Event] {
        buffer.append(chunk)
        var events: [Event] = []

        // Events are separated by a blank line (\n\n or \r\n\r\n).
        while let boundary = Self.eventBoundary(in: buffer) {
            let rawEvent = buffer.subdata(in: 0..<boundary.start)
            buffer.removeSubrange(0..<boundary.end)
            if let event = Self.parse(rawEvent) { events.append(event) }
        }
        return events
    }

    /// Scans for the first blank-line boundary, returning the event range.
    private static func eventBoundary(in data: Data) -> (start: Int, end: Int)? {
        guard data.count >= 2 else { return nil }
        var index = 0
        while index + 2 <= data.count {
            // "\n\n"
            if data[index] == 0x0A, data[index + 1] == 0x0A {
                return (index, index + 2)
            }
            if index + 4 <= data.count,
               data[index] == 0x0D, data[index + 1] == 0x0A,
               data[index + 2] == 0x0D, data[index + 3] == 0x0A {
                return (index, index + 4)
            }
            index += 1
        }
        return nil
    }

    private static func parse(_ data: Data) -> Event? {
        guard let string = String(data: data, encoding: .utf8), !string.isEmpty else { return nil }
        var eventName: String?
        var payload = ""
        var id: String?
        var hasData = false

        for line in string.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
            if line.isEmpty || line.hasPrefix(":") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let field = String(line[line.startIndex..<colon])
            var value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }

            switch field {
            case "event": eventName = value
            case "data":
                payload += (hasData ? "\n" : "") + value
                hasData = true
            case "id": id = value
            default: break
            }
        }

        guard hasData else { return nil }
        return Event(event: eventName, data: payload, id: id)
    }
}

// MARK: - HTTP client

enum HTTPMethod: String {
    case get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"
}

struct HTTPRequest {
    var url: URL
    var method: HTTPMethod = .get
    var headers: [String: String] = [:]
    var body: Data?
    var timeout: TimeInterval = 120
}

/// Shared URLSession with sane timeouts. Streaming requests override the
/// resource timeout because a long reasoning turn can idle for minutes.
enum HTTPClient {

    static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3_600
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static let uploadSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.apexagent.upload")
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 86_400
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config)
    }()

    static let shared: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config)
    }()

    // MARK: Plain request

    static func send(_ request: HTTPRequest) async throws -> (Data, HTTPURLResponse) {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout
        for (key, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: key) }

        let (data, response) = try await shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.decoding("Non-HTTP response")
        }
        return (data, http)
    }

    static func sendJSON(_ request: HTTPRequest) async throws -> Any {
        let (data, http) = try await send(request)
        let requestID = http.value(forHTTPHeaderField: "x-request-id")
            ?? http.value(forHTTPHeaderField: "request-id")
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw mapError(status: http.statusCode, body: body, headers: http, requestID: requestID)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw LLMError.decoding(String(data: data.prefix(300), encoding: .utf8) ?? "binary")
        }
        return object
    }

    // MARK: Streaming request

    /// Opens an SSE stream and yields parsed events. The caller maps vendor
    /// event names to `LLMStreamEvent`.
    static func stream(_ request: HTTPRequest) -> AsyncThrowingStream<SSEParser.Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: request.url)
                    urlRequest.httpMethod = request.method.rawValue
                    urlRequest.httpBody = request.body
                    urlRequest.timeoutInterval = request.timeout
                    for (key, value) in request.headers {
                        urlRequest.setValue(value, forHTTPHeaderField: key)
                    }

                    let (bytes, response) = try await streamingSession.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMError.decoding("Non-HTTP response")
                    }

                    guard (200..<300).contains(http.statusCode) else {
                        // Error bodies arrive as a normal body on non-2xx.
                        var body = ""
                        for try await line in bytes.lines {
                            body += line
                            if body.count > 4_000 { break }
                        }
                        throw mapError(
                            status: http.statusCode,
                            body: body,
                            headers: http,
                            requestID: http.value(forHTTPHeaderField: "x-request-id")
                        )
                    }

                    var parser = SSEParser()
                    var pending = Data()
                    for try await byte in bytes {
                        pending.append(byte)
                        // Flush at newline boundaries to keep the parser cheap.
                        if byte == 0x0A {
                            for event in parser.consume(pending) {
                                if event.data == "[DONE]" {
                                    continuation.finish()
                                    return
                                }
                                continuation.yield(event)
                            }
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                    for event in parser.consume(pending) where event.data != "[DONE]" {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: LLMError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Error mapping

    static func mapError(status: Int, body: String, headers: HTTPURLResponse? = nil, requestID: String? = nil) -> Error {
        let lowered = body.lowercased()
        if status == 429 {
            let retry = headers?.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
            return LLMError.rateLimited(retryAfter: retry)
        }
        if lowered.contains("context_length") || lowered.contains("too many tokens")
            || lowered.contains("maximum context") || lowered.contains("prompt is too long") {
            return LLMError.contextOverflow
        }
        if status == 404 || lowered.contains("model_not_found") || lowered.contains("does not exist") {
            return LLMError.modelUnavailable(model: extractModelName(from: body) ?? "unknown")
        }
        return LLMError.http(status: status, body: body, requestID: requestID)
    }

    private static func extractModelName(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = object["error"] as? [String: Any] {
            if let model = error["model"] as? String { return model }
            if let message = error["message"] as? String { return message }
        }
        if let model = object["model"] as? String { return model }
        return nil
    }
}

// MARK: - JSON helpers

enum JSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        return try encoder.encode(value)
    }

    static func stringify(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.serializeFragments(object) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func dictionary(from value: Any?) -> [String: Any] {
        value as? [String: Any] ?? [:]
    }

    static func array(from value: Any?) -> [[String: Any]] {
        value as? [[String: Any]] ?? []
    }
}

private extension JSONSerialization {
    static func serializeFragments(_ object: Any) throws -> Data {
        try data(withJSONObject: object, options: [.fragmentsAllowed])
    }
}
