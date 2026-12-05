//
//  WebSearchTool.swift
//  ApexAgent
//
//  `web_search_deep` — real-time search with extraction and citations.
//
//  Provider chain (first configured wins, every step is tried on failure):
//    1. Self-hosted backend (if preferred and configured)
//    2. Tavily  (search + extracted content + optional answer)
//    3. Exa     (neural search + text contents)
//    4. Serper  (Google results + scrape)
//    5. Gemini  (Google Search grounding)
//    6. DuckDuckGo HTML (keyless fallback — always available)
//

import Foundation

struct WebSearchTool: AgentTool {

    let name = "web_search_deep"
    let risk: ToolRisk = .read
    let isConcurrencySafe = true

    private let secrets: KeychainManager
    private let settings: AppSettings
    private let selfHosted: SelfHostedClient

    init(secrets: KeychainManager, settings: AppSettings) {
        self.secrets = secrets
        self.settings = settings
        self.selfHosted = SelfHostedClient(secrets: secrets)
    }

    let description = """
    Real-time web search with full content extraction. Returns ranked results with verified URLs, \
    extracted page markdown, and a synthesised answer when available.
    Use for: current events, prices, documentation, releases, people, anything after your training cutoff.
    Do NOT use for: pure reasoning, code you can write yourself, or content already in the conversation.
    Always cite the URLs you use in your final answer.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "query": {"type": "string", "description": "The search query. Be specific; include year/version when relevant."},
        "depth": {"type": "string", "enum": ["quick", "standard", "advanced"], "description": "quick = snippets only; standard = snippets + extract top 3; advanced = full extraction + answer synthesis."},
        "max_results": {"type": "integer", "description": "How many results to return (1-12). Default 6.", "minimum": 1, "maximum": 12},
        "fetch_urls": {"type": "array", "items": {"type": "string"}, "description": "Optional specific URLs to additionally extract in full."},
        "recency_days": {"type": "integer", "description": "Optional freshness window in days (e.g. 7 for this week)."}
      },
      "required": ["query"]
    }
    """

    // MARK: - Approval

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? {
        // Reading public pages is safe; explicit URL fetching is still read-only.
        nil
    }

    // MARK: - Execute

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let query = ToolArgs.string(call, "query") ?? ToolArgs.string(call, "q") ?? ""
        guard !query.isEmpty else {
            return .failure("Missing query", hint: "Pass a non-empty `query` string.")
        }

        let depth = ToolArgs.string(call, "depth") ?? "standard"
        let maxResults = min(12, max(1, ToolArgs.int(call, "max_results", default: 6)))
        let extraURLs = ToolArgs.stringArray(call, "fetch_urls")
        let recency = call.argumentsDictionary["recency_days"] as? Int

        context.progress("Searching: \(query)")

        var attempts: [String] = []

        // 1. Self-hosted
        if await settings.preferSelfHostedBackend, await selfHosted.isConfigured {
            do {
                let response = try await selfHosted.search(query: query,
                                                           depth: depth,
                                                           maxResults: maxResults)
                context.progress("Search complete · \(response.results.count) results")
                return format(query: query,
                              answer: response.answer,
                              hits: response.results.map {
                                  .init(title: $0.title, url: $0.url, content: $0.content, score: $0.score)
                              },
                              engine: "self-hosted/\(response.engine ?? "backend")")
            } catch {
                attempts.append("self-hosted: \(error.localizedDescription)")
            }
        }

        // 2. Tavily
        if let key = await secrets.value(for: .tavily), !key.isEmpty {
            do {
                let response = try await searchTavily(query: query, key: key, depth: depth,
                                                      maxResults: maxResults, recencyDays: recency)
                return format(query: query, answer: response.answer, hits: response.hits, engine: "tavily")
            } catch {
                attempts.append("tavily: \(error.localizedDescription)")
            }
        }

        // 3. Exa
        if let key = await secrets.value(for: .exa), !key.isEmpty {
            do {
                let hits = try await searchExa(query: query, key: key, maxResults: maxResults, recencyDays: recency)
                return format(query: query, answer: nil, hits: hits, engine: "exa")
            } catch {
                attempts.append("exa: \(error.localizedDescription)")
            }
        }

        // 4. Serper
        if let key = await secrets.value(for: .serper), !key.isEmpty {
            do {
                let hits = try await searchSerper(query: query, key: key, maxResults: maxResults, recencyDays: recency)
                return format(query: query, answer: nil, hits: hits, engine: "serper")
            } catch {
                attempts.append("serper: \(error.localizedDescription)")
            }
        }

        // 5. Gemini grounding
        if let key = await secrets.value(for: .gemini), !key.isEmpty {
            do {
                let (answer, hits) = try await searchGeminiGrounding(query: query, key: key)
                if !hits.isEmpty || !answer.isEmpty {
                    return format(query: query, answer: answer, hits: hits, engine: "gemini-grounding")
                }
            } catch {
                attempts.append("gemini: \(error.localizedDescription)")
            }
        }

        // 6. DuckDuckGo — keyless, always tried last.
        do {
            var hits = try await searchDuckDuckGo(query: query, maxResults: maxResults)
            if depth != "quick", !hits.isEmpty {
                hits = await enrich(hits: hits, limit: depth == "advanced" ? 3 : 2)
            }
            guard !hits.isEmpty else {
                return ToolResult(
                    content: "No results from any engine. Attempts: \(attempts.joined(separator: "; ")). Try a different query or use browser_automate.",
                    isError: true,
                    displaySummary: "No search results"
                )
            }
            return format(query: query, answer: nil, hits: hits, engine: "duckduckgo")
        } catch {
            attempts.append("duckduckgo: \(error.localizedDescription)")
        }

        // Explicitly configured URLs still worth extracting.
        if !extraURLs.isEmpty {
            let extracted = await enrich(hits: extraURLs.map { SearchHit(title: $0, url: $0, content: "", score: nil) },
                                         limit: extraURLs.count)
            if !extracted.isEmpty {
                return format(query: query, answer: nil, hits: extracted, engine: "direct-fetch")
            }
        }

        return .failure(
            "All search engines failed: \(attempts.joined(separator: "; "))",
            hint: "Add a Tavily/Serper/Exa key in Settings → Tools, or use browser_automate on a search URL."
        )
    }

    // MARK: - Result formatting

    struct SearchHit: Sendable {
        var title: String
        var url: String
        var content: String
        var score: Double?
        var published: String?
    }

    private func format(query: String, answer: String?, hits: [SearchHit], engine: String) -> ToolResult {
        var lines: [String] = []
        lines.append("SEARCH: \(query)")
        lines.append("ENGINE: \(engine)")
        lines.append("RESULTS: \(hits.count)")
        lines.append("")

        if let answer, !answer.isEmpty {
            lines.append("## Synthesised answer")
            lines.append(BidiText.containsRTLScript(answer) ? answer : answer)
            lines.append("")
        }

        for (index, hit) in hits.enumerated() {
            lines.append("### [\(index + 1)] \(hit.title.isEmpty ? hit.url : hit.title)")
            lines.append("URL: \(hit.url)")
            if let published = hit.published { lines.append("Published: \(published)") }
            if let score = hit.score { lines.append(String(format: "Relevance: %.2f", score)) }
            let body = hit.content.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(body.isEmpty ? "(no extracted content)" : String(body.prefix(4_000)))
            lines.append("")
        }

        lines.append("Cite as markdown links: [title](url). Use only URLs listed above.")

        return ToolResult(
            content: lines.joined(separator: "\n"),
            displaySummary: "\(hits.count) results · \(engine)"
        )
    }

    // MARK: - Tavily

    private struct TavilyResponse {
        var answer: String?
        var hits: [SearchHit]
    }

    private func searchTavily(query: String, key: String, depth: String, maxResults: Int, recencyDays: Int?) async throws -> TavilyResponse {
        var payload: [String: Any] = [
            "query": query,
            "max_results": maxResults,
            "search_depth": depth == "quick" ? "basic" : "advanced",
            "include_answer": depth == "advanced" ? "advanced" : true,
            "include_raw_content": true
        ]
        if let recencyDays { payload["days"] = recencyDays }

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.tavily.com/search")!,
            method: .post,
            headers: ["Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: {
                var withKey = payload
                withKey["api_key"] = key
                return withKey
            }()),
            timeout: 60
        ))

        guard let root = object as? [String: Any] else { throw LLMError.decoding("tavily root") }
        let results = (root["results"] as? [[String: Any]] ?? []).map { item in
            SearchHit(
                title: item["title"] as? String ?? "",
                url: item["url"] as? String ?? "",
                content: (item["raw_content"] as? String) ?? (item["content"] as? String) ?? "",
                score: item["score"] as? Double,
                published: item["published_date"] as? String
            )
        }
        return TavilyResponse(answer: root["answer"] as? String, hits: results)
    }

    // MARK: - Exa

    private func searchExa(query: String, key: String, maxResults: Int, recencyDays: Int?) async throws -> [SearchHit] {
        var payload: [String: Any] = [
            "query": query,
            "numResults": maxResults,
            "type": "auto",
            "contents": ["text": ["maxCharacters": 4_000] as [String: Any]] as [String: Any]
        ]
        if let recencyDays {
            let date = Calendar.current.date(byAdding: .day, value: -recencyDays, to: Date())!
            payload["startPublishedDate"] = ISO8601DateFormatter().string(from: date)
        }

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.exa.ai/search")!,
            method: .post,
            headers: ["x-api-key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: payload),
            timeout: 60
        ))

        guard let root = object as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            throw LLMError.decoding("exa results")
        }
        return results.map { item in
            SearchHit(
                title: item["title"] as? String ?? "",
                url: item["url"] as? String ?? "",
                content: item["text"] as? String ?? "",
                score: item["score"] as? Double,
                published: item["publishedDate"] as? String
            )
        }
    }

    // MARK: - Serper

    private func searchSerper(query: String, key: String, maxResults: Int, recencyDays: Int?) async throws -> [SearchHit] {
        var payload: [String: Any] = ["q": query, "num": maxResults]
        if let recencyDays {
            payload["tbs"] = recencyDays <= 1 ? "qdr:d" : (recencyDays <= 7 ? "qdr:w" : "qdr:m")
        }

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://google.serper.dev/search")!,
            method: .post,
            headers: ["X-API-KEY": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: payload),
            timeout: 45
        ))

        guard let root = object as? [String: Any],
              let organic = root["organic"] as? [[String: Any]] else {
            throw LLMError.decoding("serper organic")
        }
        return organic.prefix(maxResults).map { item in
            SearchHit(
                title: item["title"] as? String ?? "",
                url: item["link"] as? String ?? "",
                content: item["snippet"] as? String ?? "",
                score: nil,
                published: item["date"] as? String
            )
        }
    }

    // MARK: - Gemini grounding

    private func searchGeminiGrounding(query: String, key: String) async throws -> (String, [SearchHit]) {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")!
        let payload: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": "Research this and answer concisely with facts: \(query)"]]]],
            "tools": [["google_search": [:] ]],
            "generationConfig": ["temperature": 0.2]
        ]

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: url,
            method: .post,
            headers: ["x-goog-api-key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: payload),
            timeout: 90
        ))

        guard let root = object as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let first = candidates.first else {
            throw LLMError.decoding("gemini grounding")
        }

        let parts = (first["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let answer = parts.compactMap { $0["text"] as? String }.joined()

        var hits: [SearchHit] = []
        let metadata = first["groundingMetadata"] as? [String: Any]
        let chunks = metadata?["groundingChunks"] as? [[String: Any]] ?? []
        for chunk in chunks {
            if let web = chunk["web"] as? [String: Any],
               let uri = web["uri"] as? String {
                hits.append(SearchHit(title: web["title"] as? String ?? uri, url: uri, content: "", score: nil))
            }
        }
        return (answer, hits)
    }

    // MARK: - DuckDuckGo (keyless)

    private func searchDuckDuckGo(query: String, maxResults: Int) async throws -> [SearchHit] {
        guard var components = URLComponents(string: "https://html.duckduckgo.com/html/") else {
            throw LLMError.invalidBaseURL
        }
        components.queryItems = [URLQueryItem(name: "q", value: query)]

        var request = URLRequest(url: components.url!)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")

        let (data, response) = try await HTTPClient.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            throw LLMError.http(status: (response as? HTTPURLResponse)?.statusCode ?? 500,
                                body: "DuckDuckGo unavailable", requestID: nil)
        }

        // Parse result anchors: <a class="result__a" href="...">Title</a>
        var hits: [SearchHit] = []
        let pattern = #"<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#
        let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
        let ns = html as NSString
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 3 else { continue }
            var link = ns.substring(with: match.range(at: 1))
            let title = Self.stripHTML(ns.substring(with: match.range(at: 2)))

            // DDG wraps links in a redirect: /l/?uddg=<encoded>
            if link.contains("uddg="),
               let components = URLComponents(string: link.hasPrefix("http") ? link : "https://duckduckgo.com\(link)"),
               let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
                link = target
            }
            guard link.hasPrefix("http") else { continue }
            hits.append(SearchHit(title: title, url: link, content: "", score: nil))
            if hits.count >= maxResults { break }
        }

        // Snippets
        let snippetPattern = #"<a[^>]*class="result__snippet"[^>]*>(.*?)</a>"#
        if let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.dotMatchesLineSeparators]) {
            let snippets = snippetRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
                .map { Self.stripHTML(ns.substring(with: $0.range(at: 1))) }
            for (index, snippet) in snippets.enumerated() where index < hits.count {
                hits[index].content = snippet
            }
        }

        return hits
    }

    // MARK: - Extraction

    /// Fetches top results and replaces their content with clean text.
    private func enrich(hits: [SearchHit], limit: Int) async -> [SearchHit] {
        guard !hits.isEmpty else { return hits }
        let targets = Array(hits.prefix(limit))

        return await withTaskGroup(of: (Int, String?).self) { group in
            for (index, hit) in targets.enumerated() {
                group.addTask { (index, await Self.extract(urlString: hit.url)) }
            }
            var enriched = hits
            for await (index, text) in group {
                if let text, !text.isEmpty {
                    enriched[index].content = text
                }
            }
            return enriched
        }
    }

    /// Lightweight readable-text extractor: strips scripts/styles/tags and
    /// collapses whitespace. Good enough for citations; the browser tool is
    /// used when real rendering is required.
    static func extract(urlString: String) async -> String? {
        guard let url = URL(string: urlString), url.scheme?.hasPrefix("http") == true else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await HTTPClient.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count < 6_000_000,
              let html = String(data: data, encoding: .utf8) else { return nil }

        return readableText(fromHTML: html)
    }

    static func readableText(fromHTML html: String) -> String {
        var text = html
        // Drop non-content regions.
        for pattern in [
            #"<script[\s\S]*?</script>"#,
            #"<style[\s\S]*?</style>"#,
            #"<noscript[\s\S]*?</noscript>"#,
            #"<svg[\s\S]*?</svg>"#,
            #"<nav[\s\S]*?</nav>"#,
            #"<footer[\s\S]*?</footer>"#,
            #"<header[\s\S]*?</header>"#,
            #"<!--[\s\S]*?-->"#
        ] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        // Prefer <article> or <main> when present.
        if let article = firstMatch(#"<article[\s\S]*?</article>"#, in: text) ?? firstMatch(#"<main[\s\S]*?</main>"#, in: text) {
            text = article
        }
        text = stripHTML(text)
        return String(text.prefix(12_000))
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(location: 0, length: (text as NSString).length)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return (text as NSString).substring(with: match.range)
    }

    static func stripHTML(_ html: String) -> String {
        var text = html
        // Preserve block structure as newlines.
        text = text.replacingOccurrences(of: #"<(br|/p|/div|/li|/h[1-6]|/tr)[^>]*>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)

        // Decode the common entities.
        let entities: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&#39;": "'", "&apos;": "'", "&nbsp;": " ", "&mdash;": "—",
            "&ndash;": "–", "&hellip;": "…", "&rsquo;": "’", "&lsquo;": "‘"
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(of: #"&#(\d+);"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
