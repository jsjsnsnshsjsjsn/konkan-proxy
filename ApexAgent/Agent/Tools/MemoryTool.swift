//
//  MemoryTool.swift
//  ApexAgent
//
//  `recall_memory` and `remember` — explicit access to long-term memory so the
//  model can pull context on demand and persist durable facts mid-run.
//

import Foundation
import SwiftData

struct MemoryTool: AgentTool {

    let name = "remember"
    let risk: ToolRisk = .write
    let isConcurrencySafe = true

    private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// SwiftData contexts are main-actor bound in this app, so the work is
    /// performed inside `MainActor.run`; `Persistence.container` is itself
    /// nonisolated and safe to read from anywhere.
    private var container: ModelContainer { Persistence.container }

    let description = """
    Stores a durable fact about the user or their projects so future sessions remember it. \
    Use sparingly and only for things that will still matter later: preferences ("answers in Sorani"), \
    stack ("uses FastAPI + SwiftUI"), fixed identifiers (repo names, deployment URLs), and working style. \
    Never store secrets, tokens, or one-off task details.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "content": {"type": "string", "description": "One self-contained sentence, third person."},
        "kind": {"type": "string", "enum": ["preference", "fact", "procedure", "projectContext", "fileReference"]},
        "importance": {"type": "number", "description": "0-1. Use 0.9+ for hard constraints the user stated explicitly."}
      },
      "required": ["content", "kind"]
    }
    """

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? { nil }

    @MainActor
    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        guard settings.memoryEnabled else {
            return ToolResult(content: "Memory is disabled in Settings; nothing stored.", displaySummary: "Memory disabled")
        }

        let content = ToolArgs.string(call, "content") ?? ""
        guard content.count >= 8 else {
            return .failure("Memory content too short", hint: "Provide a full, self-contained sentence.")
        }
        let kind = MemoryKind(rawValue: ToolArgs.string(call, "kind") ?? "fact") ?? .fact
        let importance = min(1, max(0, ToolArgs.double(call, "importance", default: 0.7)))

        // Guard against secrets ever being persisted.
        if Self.looksSecret(content) {
            return .failure("Refused: content looks like a credential.",
                            hint: "Never store API keys, tokens, or passwords in memory.")
        }

        let store = MemoryStore(context: ModelContext(container))
        let record = store.remember(content, kind: kind, importance: importance, source: "agent:\(context.conversationID)")
        context.progress("Remembered (\(kind.displayName))")
        return ToolResult(
            content: record == nil ? "Stored." : "Stored memory #\(record!.id.prefix(8)) [\(kind.rawValue)]: \(content)",
            displaySummary: "Remembered: \(content.prefix(60))"
        )
    }

    static func looksSecret(_ text: String) -> Bool {
        let patterns = [
            #"sk-[A-Za-z0-9]{20,}"#,
            #"ghp_[A-Za-z0-9]{20,}"#,
            #"AIza[0-9A-Za-z\-_]{30,}"#,
            #"xox[baprs]-[A-Za-z0-9-]{10,}"#,
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
            || text.lowercased().contains("api key is ")
            || text.lowercased().contains("password is ")
    }
}

// MARK: - Recall

struct RecallMemoryTool: AgentTool {

    let name = "recall_memory"
    let risk: ToolRisk = .read
    let isConcurrencySafe = true

    private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// SwiftData contexts are main-actor bound in this app, so the work is
    /// performed inside `MainActor.run`; `Persistence.container` is itself
    /// nonisolated and safe to read from anywhere.
    private var container: ModelContainer { Persistence.container }

    let description = """
    Searches long-term memory for anything relevant to a topic: the user's preferences, prior \
    decisions, project context, or files produced in earlier sessions. Call this at the start of a \
    task when the user references "last time", "my project", or "as we discussed".
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "query": {"type": "string", "description": "What to search for."},
        "limit": {"type": "integer", "description": "Max records (default 8)."}
      },
      "required": ["query"]
    }
    """

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? { nil }

    @MainActor
    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        guard settings.memoryEnabled else {
            return ToolResult(content: "Memory is disabled; no recalled context.", displaySummary: "Memory disabled")
        }
        let query = ToolArgs.string(call, "query") ?? ""
        guard !query.isEmpty else { return .failure("Missing query") }

        let store = MemoryStore(context: ModelContext(container))
        let records = store.recall(query: query, limit: min(20, max(1, ToolArgs.int(call, "limit", default: 8))))

        guard !records.isEmpty else {
            return ToolResult(content: "No relevant memories for “\(query)”.",
                              displaySummary: "0 memories")
        }
        let lines = records.map { "• [\($0.kind.displayName)] \($0.content)" }
        return ToolResult(content: "Recalled \(records.count) memory record(s):\n" + lines.joined(separator: "\n"),
                          displaySummary: "\(records.count) memories")
    }
}
