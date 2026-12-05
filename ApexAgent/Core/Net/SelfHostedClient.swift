//
//  SelfHostedClient.swift
//  ApexAgent
//
//  Typed client for the bundled FastAPI backend (backend/server.py).
//  The app uses it when the user prefers their own VPS/Cloud Run over
//  third-party tool APIs: search, sandbox, browser, document conversion and
//  media processing all proxy through one authenticated URL.
//

import Foundation

actor SelfHostedClient {

    private let secrets: KeychainManager

    /// Resolved once on first use. Caching avoids re-entering the Keychain
    /// actor mid-request (which is legal but noisy) and keeps the hot path
    /// synchronous.
    private var cachedBaseURL: URL?
    private var cachedToken: String?
    private var didResolve = false

    init(secrets: KeychainManager = .shared) {
        self.secrets = secrets
    }

    private func resolve() async {
        guard !didResolve else { return }
        didResolve = true
        if let raw = await secrets.value(for: .selfHostedBaseURL) {
            cachedBaseURL = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        cachedToken = await secrets.value(for: .selfHostedToken)
    }

    /// Call after the user edits the endpoint in Settings.
    func invalidate() {
        didResolve = false
        cachedBaseURL = nil
        cachedToken = nil
    }

    // MARK: - Availability

    var isConfigured: Bool {
        get async {
            await resolve()
            guard let base = cachedBaseURL else { return false }
            return base.scheme == "https" || base.host == "localhost" || base.host == "127.0.0.1"
        }
    }

    private func headers() async -> [String: String] {
        await resolve()
        var result = ["Content-Type": "application/json"]
        if let token = cachedToken, !token.isEmpty {
            result["Authorization"] = "Bearer \(token)"
        }
        return result
    }

    private func requireBase() async throws -> URL {
        await resolve()
        guard let base = cachedBaseURL else {
            throw SelfHostedError.notConfigured
        }
        return base
    }

    // MARK: - Health

    struct Health: Decodable, Sendable {
        var status: String
        var tools: [String]?
        var version: String?
        var ffmpeg: Bool?
        var playwright: Bool?
        var pandoc: Bool?
    }

    func health() async throws -> Health {
        let base = try await requireBase()
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("health"),
            headers: await headers(),
            timeout: 20
        ))
        guard let dict = object as? [String: Any] else { throw SelfHostedError.malformed("health") }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(Health.self, from: data)
    }

    // MARK: - Search

    struct SearchHit: Decodable, Sendable {
        var title: String
        var url: String
        var content: String
        var score: Double?
    }

    struct SearchResponse: Decodable, Sendable {
        var query: String
        var answer: String?
        var results: [SearchHit]
        var engine: String?
    }

    func search(query: String, depth: String = "advanced", maxResults: Int = 8) async throws -> SearchResponse {
        let base = try await requireBase()
        let body = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "depth": depth,
            "max_results": maxResults
        ])
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/search"),
            method: .post,
            headers: await headers(),
            body: body,
            timeout: 90
        ))
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(SearchResponse.self, from: data)
    }

    /// Reads a URL and returns clean markdown (trafilatura/readability);
    /// falls back to Playwright rendering when JS is required.
    struct FetchResponse: Decodable, Sendable {
        var url: String
        var title: String?
        var markdown: String
        var status: Int?
    }

    func fetch(url: String, renderJS: Bool = false) async throws -> FetchResponse {
        let base = try await requireBase()
        let body = try JSONSerialization.data(withJSONObject: ["url": url, "render_js": renderJS])
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/fetch"),
            method: .post,
            headers: await headers(),
            body: body,
            timeout: 120
        ))
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(FetchResponse.self, from: data)
    }

    // MARK: - Sandbox

    struct ExecutionResult: Decodable, Sendable {
        var stdout: String
        var stderr: String
        var exit_code: Int
        var duration_ms: Int?
        var files: [RemoteArtifact]?
    }

    struct RemoteArtifact: Decodable, Sendable {
        var name: String
        var url: String
        var bytes: Int?
    }

    func execute(code: String, language: String, timeoutSeconds: Int = 120, files: [String] = []) async throws -> ExecutionResult {
        let base = try await requireBase()
        let body = try JSONSerialization.data(withJSONObject: [
            "code": code,
            "language": language,
            "timeout": timeoutSeconds,
            "files": files
        ])
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/sandbox/execute"),
            method: .post,
            headers: await headers(),
            body: body,
            timeout: TimeInterval(timeoutSeconds + 60)
        ))
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(ExecutionResult.self, from: data)
    }

    /// Downloads an artifact produced by the sandbox directly into the vault.
    func download(_ artifact: RemoteArtifact, to directory: URL) async throws -> URL {
        let base = try await requireBase()
        let url = artifact.url.hasPrefix("http") ? URL(string: artifact.url)! : base.appendingPathComponent(artifact.url)
        let (data, http) = try await HTTPClient.send(HTTPRequest(url: url, headers: await headers(), timeout: 300))
        guard (200..<300).contains(http.statusCode) else {
            throw SelfHostedError.http(http.statusCode)
        }
        let destination = directory.appendingPathComponent(artifact.name)
        try data.write(to: destination, options: .atomic)
        return destination
    }

    // MARK: - Browser

    struct BrowserAction: Sendable {
        var type: String       // goto, click, type, scroll, screenshot, extract, wait
        var selector: String?
        var text: String?
        var url: String?
        var amount: Int?
    }

    struct BrowserResult: Decodable, Sendable {
        var url: String
        var title: String?
        var screenshot_b64: String?
        var text: String?
        var html: String?
        var ok: Bool?
        var error: String?
    }

    func browser(actions: [BrowserAction], sessionID: String?) async throws -> BrowserResult {
        let base = try await requireBase()
        let payload: [String: Any] = [
            "actions": actions.map { action -> [String: Any] in
                var dict: [String: Any] = ["type": action.type]
                if let selector = action.selector { dict["selector"] = selector }
                if let text = action.text { dict["text"] = text }
                if let url = action.url { dict["url"] = url }
                if let amount = action.amount { dict["amount"] = amount }
                return dict
            },
            "session_id": sessionID ?? ""
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/browser/run"),
            method: .post,
            headers: await headers(),
            body: body,
            timeout: 180
        ))
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(BrowserResult.self, from: data)
    }

    // MARK: - Documents

    struct ExtractionResult: Sendable {
        var markdown: String
        var pageCount: Int?
    }

    /// Uploads a document (multipart) for server-side text extraction
    /// (Pandoc for DOCX/PPTX, pdftotext for PDF, openpyxl for XLSX).
    func extractDocument(fileURL: URL, mimeType: String) async throws -> String {
        let base = try await requireBase()
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType.isEmpty ? "application/octet-stream" : mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: fileURL, options: .mappedIfSafe))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var headers = await headers()
        headers["Content-Type"] = "multipart/form-data; boundary=\(boundary)"

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/documents/extract"),
            method: .post,
            headers: headers,
            body: body,
            timeout: 300
        ))
        guard let dict = object as? [String: Any], let text = dict["markdown"] as? String else {
            throw SelfHostedError.malformed("document extract")
        }
        return text
    }

    /// Converts markdown/HTML to a polished PDF server-side (WeasyPrint) when
    /// available; the app falls back to its own renderer otherwise.
    func renderPDF(markdown: String, title: String, theme: String = "luxury") async throws -> Data {
        let base = try await requireBase()
        let body = try JSONSerialization.data(withJSONObject: [
            "markdown": markdown,
            "title": title,
            "theme": theme
        ])
        let (data, http) = try await HTTPClient.send(HTTPRequest(
            url: base.appendingPathComponent("tools/documents/pdf"),
            method: .post,
            headers: await headers(),
            body: body,
            timeout: 180
        ))
        guard (200..<300).contains(http.statusCode) else { throw SelfHostedError.http(http.statusCode) }
        return data
    }

    // MARK: - Media

    struct MediaProbeResult: Decodable, Sendable {
        var duration: Double?
        var width: Int?
        var height: Int?
        var frames: [String]?      // base64 JPEGs
        var transcript: String?
    }

    /// Server-side FFmpeg: frames + optional Whisper transcript for huge videos
    /// that would be slow to process on device.
    func probeMedia(fileURL: URL, frames: Int = 8, transcribe: Bool = false) async throws -> MediaProbeResult {
        let base = try await requireBase()
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in [("frames", "\(frames)"), ("transcribe", transcribe ? "true" : "false")] {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: fileURL, options: .mappedIfSafe))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var headers = await headers()
        headers["Content-Type"] = "multipart/form-data; boundary=\(boundary)"

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: base.appendingPathComponent("tools/media/probe"),
            method: .post,
            headers: headers,
            body: body,
            timeout: 600
        ))
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(MediaProbeResult.self, from: data)
    }
}

enum SelfHostedError: LocalizedError {
    case notConfigured
    case http(Int)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "No self-hosted backend URL is set. Add one in Settings → Execution Backend, or use the third-party tool APIs."
        case .http(let status):
            return "Self-hosted backend returned HTTP \(status)."
        case .malformed(let endpoint):
            return "Self-hosted backend returned an unexpected payload for \(endpoint)."
        }
    }
}
