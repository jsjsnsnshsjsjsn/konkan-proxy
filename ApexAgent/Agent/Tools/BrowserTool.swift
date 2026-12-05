//
//  BrowserTool.swift
//  ApexAgent
//
//  `browser_automate` — drives a real remote Chromium and streams viewport
//  screenshots into the Live Browser tab.
//
//  Every call returns a fresh element map so the model chooses selectors from
//  observed reality instead of hallucinating CSS. Submitting forms and clicking
//  purchase-like buttons is gated behind human approval.
//

import Foundation

struct BrowserTool: AgentTool {

    let name = "browser_automate"
    let risk: ToolRisk = .read
    /// A browser session is stateful; never run two navigations concurrently.
    let isConcurrencySafe = false

    private let service: BrowserAutomationService

    init(service: BrowserAutomationService) {
        self.service = service
    }

    let description = """
    Drives a real Chromium browser in the cloud: navigate, click, type, scroll, extract tables, \
    and receive viewport screenshots. Use for sites that need JavaScript, logins, or multi-step flows \
    (dashboards, forms, checkout, web apps) where plain search/fetch returns nothing useful.

    Each call runs a script of actions in order and returns the final page state plus a numbered list \
    of interactive elements with ready-to-use selectors. Form submission and purchase buttons require \
    user approval — describe the intent in `purpose` so the approval prompt is meaningful.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "purpose": {"type": "string", "description": "One sentence: what this navigation accomplishes, shown to the user if approval is needed."},
        "start_url": {"type": "string", "description": "URL to open first. Omit to continue from the current page."},
        "actions": {
          "type": "array",
          "description": "Ordered actions to perform after navigation.",
          "items": {
            "type": "object",
            "properties": {
              "type": {"type": "string", "enum": ["goto", "click", "type", "press", "scroll", "wait", "select", "hover", "back", "extract_text", "extract_table", "screenshot"]},
              "selector": {"type": "string", "description": "CSS or Playwright selector. Prefer the selectors returned by a previous call."},
              "value": {"type": "string", "description": "Text to type, key to press, or option value."},
              "url": {"type": "string"},
              "amount": {"type": "integer", "description": "Scroll pixels or wait milliseconds."}
            },
            "required": ["type"]
          }
        },
        "extract": {"type": "string", "enum": ["none", "text", "table", "links", "all"], "description": "What to pull from the final page."},
        "submit": {"type": "boolean", "description": "Set true when the script submits a form, confirms a purchase, or sends a message. Requires approval."}
      },
      "required": ["purpose"]
    }
    """

    // MARK: - Approval

    /// Read-only navigation runs freely. Anything that submits, purchases,
    /// sends, or posts is surfaced to the human first.
    func approvalRequest(for call: ToolCall) -> ApprovalRequest? {
        let purpose = ToolArgs.string(call, "purpose") ?? "Browser action"
        let submit = ToolArgs.bool(call, "submit", default: false)
        let actions = ToolArgs.objectArray(call, "actions")
        let target = ToolArgs.string(call, "start_url")

        let riskySelectors = ["submit", "buy", "purchase", "pay", "checkout", "delete", "confirm", "send", "post", "publish", "order"]
        let clicksRisky = actions.contains { action in
            guard (action["type"] as? String) == "click" else { return false }
            let selector = (action["selector"] as? String ?? "").lowercased()
            return riskySelectors.contains { selector.contains($0) }
        }

        guard submit || clicksRisky else { return nil }

        let plan = actions.map { action -> String in
            let type = action["type"] as? String ?? "?"
            let selector = action["selector"] as? String ?? ""
            let value = action["value"] as? String ?? ""
            return "• \(type) \(selector.isEmpty ? "" : selector) \(value.isEmpty ? "" : "→ \(value.prefix(80))")"
        }.joined(separator: "\n")

        return ApprovalRequest(
            toolName: name,
            title: "Approve browser action",
            summary: purpose,
            details: """
            Target: \(target ?? "current page")
            \(clicksRisky ? "⚠️ This clicks a submit/purchase control." : "This submits data to a website.")

            Actions:
            \(plan.isEmpty ? "(navigation only)" : plan)
            """,
            risk: .external,
            target: target
        )
    }

    // MARK: - Execute

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let purpose = ToolArgs.string(call, "purpose") ?? "navigate"
        var actions: [BrowserAutomationService.Action] = []

        if let start = ToolArgs.string(call, "start_url") {
            guard URL(string: start)?.scheme?.hasPrefix("http") == true else {
                return .failure("Invalid start_url", hint: "Must be an absolute http(s) URL.")
            }
            actions.append(.init(kind: .goto, url: start))
        }

        for raw in ToolArgs.objectArray(call, "actions") {
            guard let type = raw["type"] as? String,
                  let kind = BrowserAutomationService.Action.ActionKind(rawValue: type) else { continue }
            actions.append(.init(
                kind: kind,
                selector: raw["selector"] as? String,
                value: raw["value"] as? String,
                url: raw["url"] as? String,
                amount: raw["amount"] as? Int,
                index: nil
            ))
        }

        let extract = ToolArgs.string(call, "extract") ?? "text"
        if extract == "all" || extract == "links" || extract == "table" {
            actions.append(.init(kind: extract == "table" ? .extractTable : .extractText))
        }

        context.progress("Browser: \(purpose)")

        do {
            let result = try await service.run(actions)

            if let screenshot = result.screenshot {
                context.emit(LiveUpdate(kind: .browserScreenshot(screenshot,
                                                                 url: result.url,
                                                                 action: purpose)))
            }
            context.emit(LiveUpdate(kind: .browserState(url: result.url, title: result.title)))

            if let error = result.error, !error.isEmpty {
                return ToolResult(
                    content: "BROWSER ERROR: \(error)\nURL: \(result.url)",
                    isError: true,
                    liveUpdate: LiveUpdate(kind: .browserState(url: result.url, title: result.title)),
                    displaySummary: "Browser error: \(error.prefix(90))"
                )
            }

            var sections: [String] = []
            sections.append("URL: \(result.url)")
            sections.append("TITLE: \(result.title)")

            if !result.interactiveElements.isEmpty {
                sections.append("\n## Interactive elements (use these selectors)")
                for element in result.interactiveElements.prefix(45) {
                    let role = element.role.map { "[\($0)]" } ?? ""
                    let type = element.type.map { " (\($0))" } ?? ""
                    sections.append("#\(element.id) <\(element.tag)>\(type)\(role) “\(element.label)” → \(element.selector)")
                }
            }

            if let text = result.text, !text.isEmpty {
                sections.append("\n## Page text")
                sections.append(String(text.prefix(9_000)))
            }

            if let html = result.html, extract == "table" || extract == "all" {
                let tables = TableExtractor.extract(from: html)
                if !tables.isEmpty {
                    sections.append("\n## Tables")
                    sections.append(tables.joined(separator: "\n\n"))
                }
            }

            sections.append("\nScreenshot captured and shown to the user in the Live Browser tab.")

            return ToolResult(
                content: sections.joined(separator: "\n"),
                liveUpdate: LiveUpdate(kind: .browserState(url: result.url, title: result.title)),
                displaySummary: "\(result.title.isEmpty ? result.url : result.title)"
            )
        } catch let error as BrowserError {
            return .failure(error.localizedDescription,
                            hint: "Add a Browserbase key in Settings → Tools, or set up the self-hosted Playwright backend.")
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

// MARK: - HTML table extraction

enum TableExtractor {

    static func extract(from html: String) -> [String] {
        let pattern = #"<table[\s\S]*?</table>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let tables = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .prefix(4)
            .compactMap { match -> String? in
                let tableHTML = ns.substring(with: match.range)
                return renderTable(tableHTML)
            }
        return tables
    }

    private static func renderTable(_ html: String) -> String? {
        let rowPattern = #"<tr[\s\S]*?</tr>"#
        guard let rowRegex = try? NSRegularExpression(pattern: rowPattern, options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        let rows = rowRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        var lines: [String] = []
        for row in rows.prefix(60) {
            let rowHTML = ns.substring(with: row.range)
            let cellPattern = #"<t[hd][^>]*>([\s\S]*?)</t[hd]>"#
            guard let cellRegex = try? NSRegularExpression(pattern: cellPattern, options: [.caseInsensitive]) else { continue }
            let cellNS = rowHTML as NSString
            let cells = cellRegex.matches(in: rowHTML, range: NSRange(location: 0, length: cellNS.length))
                .map { WebSearchTool.stripHTML(cellNS.substring(with: $0.range(at: 1))) }
            if !cells.isEmpty {
                lines.append("| " + cells.joined(separator: " | ") + " |")
                if lines.count == 1 { lines.append("|" + String(repeating: "---|", count: cells.count)) }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
