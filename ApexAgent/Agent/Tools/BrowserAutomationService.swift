//
//  BrowserAutomationService.swift
//  ApexAgent
//
//  Owns the remote browser session (Browserbase / Playwright API / self-hosted)
//  and decodes screenshots for the Live Browser tab. Keeps one warm session per
//  run so cookies and logins persist across tool calls.
//

import Foundation

final actor BrowserAutomationService {

    struct Session: Sendable {
        var id: String
        var liveViewURL: String?
        var currentURL: String
        var title: String
        var createdAt: Date
    }

    struct Action: Sendable {
        var kind: ActionKind
        var selector: String?
        var value: String?
        var url: String?
        var amount: Int?
        var index: Int?

        enum ActionKind: String, Sendable {
            case goto, click, type, scroll, screenshot, extractText = "extract_text"
            case extractTable = "extract_table", wait, press, select, hover, back
        }
    }

    struct ActionResult: Sendable {
        var url: String
        var title: String
        var screenshot: Data?
        var text: String?
        var html: String?
        var interactiveElements: [InteractiveElement]
        var error: String?
    }

    struct InteractiveElement: Sendable, Identifiable {
        var id: Int
        var tag: String
        var role: String?
        var label: String
        var selector: String
        var type: String?
    }

    // MARK: State

    private var session: Session?
    private let secrets: KeychainManager
    private let settings: AppSettings
    private let selfHosted: SelfHostedClient

    init(secrets: KeychainManager = .shared, settings: AppSettings, selfHosted: SelfHostedClient? = nil) {
        self.secrets = secrets
        self.settings = settings
        self.selfHosted = selfHosted ?? SelfHostedClient(secrets: secrets)
    }

    // MARK: - Session lifecycle

    func ensureSession() async throws -> Session {
        if let session, Date().timeIntervalSince(session.createdAt) < 1_800 {
            return session
        }

        // 1. Self-hosted Playwright
        if await settings.preferSelfHostedBackend, await selfHosted.isConfigured {
            let new = Session(id: "selfhosted-\(UUID().uuidString.prefix(8))",
                              liveViewURL: nil, currentURL: "about:blank",
                              title: "Self-hosted browser", createdAt: Date())
            session = new
            return new
        }

        // 2. Browserbase
        if let key = await secrets.value(for: .browserbaseKey), !key.isEmpty {
            let created = try await createBrowserbaseSession(key: key)
            session = created
            return created
        }

        throw BrowserError.notConfigured
    }

    func close() async {
        guard let session else { return }
        if let key = await secrets.value(for: .browserbaseKey), !key.isEmpty, session.id.hasPrefix("bb-") {
            var request = URLRequest(url: URL(string: "https://api.browserbase.com/v1/sessions/\(session.id.replacingOccurrences(of: "bb-", with: ""))")!)
            request.httpMethod = "DELETE"
            request.setValue(key, forHTTPHeaderField: "X-BB-API-Key")
            _ = try? await HTTPClient.shared.data(for: request)
        }
        self.session = nil
    }

    // MARK: - Actions

    func run(_ actions: [Action]) async throws -> ActionResult {
        let session = try await ensureSession()

        if session.id.hasPrefix("selfhosted") {
            return try await runSelfHosted(actions: actions, session: session)
        }
        return try await runBrowserbase(actions: actions, session: session)
    }

    // MARK: - Browserbase (Stagehand-style action script)

    private func createBrowserbaseSession(key: String) async throws -> Session {
        let payload: [String: Any] = [
            "projectId": await secrets.value(for: .browserbaseProject) ?? "",
            "browserSettings": [
                "viewport": ["width": 1280, "height": 900],
                "blockAds": true,
                "solveCaptchas": true
            ]
        ]
        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.browserbase.com/v1/sessions")!,
            method: .post,
            headers: ["X-BB-API-Key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: payload),
            timeout: 60
        ))
        guard let root = object as? [String: Any],
              let id = root["id"] as? String else {
            throw BrowserError.sessionFailed("Browserbase did not return a session id")
        }
        let connectURL = root["connectUrl"] as? String
        return Session(id: "bb-\(id)",
                       liveViewURL: connectURL,
                       currentURL: "about:blank",
                       title: "Browserbase session",
                       createdAt: Date())
    }

    private func runBrowserbase(actions: [Action], session: Session) async throws -> ActionResult {
        guard let key = await secrets.value(for: .browserbaseKey), !key.isEmpty else {
            throw BrowserError.notConfigured
        }
        let rawID = session.id.replacingOccurrences(of: "bb-", with: "")

        // Browserbase executes a Playwright script through the "downloads"
        // style agent endpoint. We send a declarative action list and receive
        // the final state plus a base64 screenshot.
        let script = Self.playwrightScript(actions: actions)
        let payload: [String: Any] = [
            "script": script,
            "captureScreenshot": true,
            "viewport": ["width": 1280, "height": 900]
        ]

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.browserbase.com/v1/sessions/\(rawID)/run")!,
            method: .post,
            headers: ["X-BB-API-Key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: payload),
            timeout: 180
        ))

        guard let root = object as? [String: Any] else { throw BrowserError.malformed }
        let screenshot = (root["screenshot"] as? String).flatMap { Data(base64Encoded: $0) }
        let result = ActionResult(
            url: root["url"] as? String ?? self.session?.currentURL ?? "",
            title: root["title"] as? String ?? "",
            screenshot: screenshot,
            text: root["text"] as? String,
            html: root["html"] as? String,
            interactiveElements: Self.decodeElements(root["elements"]),
            error: root["error"] as? String
        )
        self.session?.currentURL = result.url
        self.session?.title = result.title
        return result
    }

    // MARK: - Self-hosted

    private func runSelfHosted(actions: [Action], session: Session) async throws -> ActionResult {
        let remote = actions.map { action in
            SelfHostedClient.BrowserAction(
                type: action.kind == .extractText ? "extract" : action.kind.rawValue,
                selector: action.selector,
                text: action.value,
                url: action.url,
                amount: action.amount
            )
        }
        let response = try await selfHosted.browser(actions: remote, sessionID: session.id)
        let screenshot = response.screenshot_b64.flatMap { Data(base64Encoded: $0) }
        self.session?.currentURL = response.url
        self.session?.title = response.title ?? ""
        return ActionResult(
            url: response.url,
            title: response.title ?? "",
            screenshot: screenshot,
            text: response.text,
            html: response.html,
            interactiveElements: [],
            error: response.error
        )
    }

    // MARK: - Script generation

    /// Builds a Playwright script string for Browserbase's run endpoint.
    /// Selectors are JSON-escaped to avoid injection from model output.
    static func playwrightScript(actions: [Action]) -> String {
        var lines: [String] = [
            "const page = context.pages()[0] || await context.newPage();",
            "const out = { steps: [], elements: [] };"
        ]

        for action in actions {
            switch action.kind {
            case .goto:
                let url = escape(action.url ?? "about:blank")
                lines.append("await page.goto(\(url), { waitUntil: 'domcontentloaded', timeout: 45000 });")
                lines.append("await page.waitForTimeout(1200);")

            case .click:
                let selector = escape(action.selector ?? "body")
                lines.append("""
                try {
                  const target = page.locator(\(selector)).first();
                  await target.scrollIntoViewIfNeeded({ timeout: 5000 });
                  await target.click({ timeout: 10000 });
                  await page.waitForLoadState('domcontentloaded', { timeout: 20000 }).catch(() => {});
                } catch (e) { out.steps.push({ error: String(e) }); }
                """)

            case .type:
                let selector = escape(action.selector ?? "input")
                let value = escape(action.value ?? "")
                lines.append("""
                try {
                  const field = page.locator(\(selector)).first();
                  await field.click({ timeout: 8000 });
                  await field.fill(\(value));
                } catch (e) { out.steps.push({ error: String(e) }); }
                """)

            case .press:
                let key = escape(action.value ?? "Enter")
                lines.append("await page.keyboard.press(\(key));")

            case .scroll:
                let amount = action.amount ?? 800
                lines.append("await page.mouse.wheel(0, \(amount)); await page.waitForTimeout(700);")

            case .wait:
                let ms = action.amount ?? 1_500
                lines.append("await page.waitForTimeout(\(ms));")

            case .select:
                let selector = escape(action.selector ?? "select")
                let value = escape(action.value ?? "")
                lines.append("await page.locator(\(selector)).first().selectOption(\(value)).catch(() => {});")

            case .hover:
                let selector = escape(action.selector ?? "body")
                lines.append("await page.locator(\(selector)).first().hover().catch(() => {});")

            case .back:
                lines.append("await page.goBack({ waitUntil: 'domcontentloaded' }).catch(() => {});")

            case .screenshot, .extractText, .extractTable:
                break
            }

            // After every state-changing action, refresh the element map so the
            // model can choose the next selector from ground truth.
            if [.goto, .click, .type, .press, .back, .select].contains(action.kind) {
                lines.append("await page.waitForTimeout(600);")
                lines.append("out.elements = await page.evaluate(() => {")
                lines.append("  const nodes = Array.from(document.querySelectorAll('a,button,input,textarea,select,[role=button],[role=link],[contenteditable=true]'));")
                lines.append("  return nodes.slice(0, 60).map((el, i) => {")
                lines.append("    const label = (el.innerText || el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.value || el.name || '').trim().slice(0, 90);")
                lines.append("    let selector = el.tagName.toLowerCase();")
                lines.append("    if (el.id) selector += '#' + el.id;")
                lines.append("    else if (el.name) selector += '[name=\"' + el.name + '\"]';")
                lines.append("    else if (el.getAttribute('aria-label')) selector += '[aria-label=\"' + el.getAttribute('aria-label') + '\"]';")
                lines.append("    else if (label) selector += ':has-text(\"' + label.replace(/\"/g, '') + '\")';")
                lines.append("    return { index: i, tag: el.tagName.toLowerCase(), role: el.getAttribute('role'), label, selector, type: el.getAttribute('type') };")
                lines.append("  });")
                lines.append("});")
            }
        }

        // Final state capture.
        lines.append("""
        out.url = page.url();
        out.title = await page.title().catch(() => '');
        out.text = await page.evaluate(() => document.body ? document.body.innerText.slice(0, 20000) : '');
        const shot = await page.screenshot({ fullPage: false, type: 'jpeg', quality: 72 });
        return { url: out.url, title: out.title, text: out.text, elements: out.elements, screenshot: shot.toString('base64'), steps: out.steps };
        """)

        return lines.joined(separator: "\n")
    }

    private static func escape(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let json = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(json.dropFirst().dropLast())   // strip [ ]
    }

    private static func decodeElements(_ value: Any?) -> [InteractiveElement] {
        guard let array = value as? [[String: Any]] else { return [] }
        return array.compactMap { dict in
            guard let index = dict["index"] as? Int,
                  let selector = dict["selector"] as? String else { return nil }
            return InteractiveElement(
                id: index,
                tag: dict["tag"] as? String ?? "",
                role: dict["role"] as? String,
                label: dict["label"] as? String ?? "",
                selector: selector,
                type: dict["type"] as? String
            )
        }
    }
}

enum BrowserError: LocalizedError {
    case notConfigured
    case sessionFailed(String)
    case malformed

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "No browser backend is configured. Add a Browserbase key or point the self-hosted backend at your Playwright service (Settings → Tools)."
        case .sessionFailed(let detail):
            return "Could not create a browser session: \(detail)"
        case .malformed:
            return "The browser backend returned an unexpected payload."
        }
    }
}
