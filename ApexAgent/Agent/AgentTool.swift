//
//  AgentTool.swift
//  ApexAgent
//
//  Tool protocol + registry. A tool declares its JSON schema, its risk class,
//  and — crucially — a `approvalProbe` that inspects the *arguments* to decide
//  whether this specific invocation needs a human gate. That is what lets
//  "create a file" run freely while "delete a repo" stops the loop.
//

import Foundation

/// Cancellation + progress handle handed to every tool.
final class ToolContext: @unchecked Sendable {
    let toolCallID: String
    let conversationID: String
    /// Emit a live workspace update (terminal line, browser frame).
    let emit: @Sendable (LiveUpdate) -> Void
    /// Report partial progress text into the activity feed.
    let progress: @Sendable (String) -> Void

    init(toolCallID: String,
         conversationID: String,
         emit: @escaping @Sendable (LiveUpdate) -> Void,
         progress: @escaping @Sendable (String) -> Void) {
        self.toolCallID = toolCallID
        self.conversationID = conversationID
        self.emit = emit
        self.progress = progress
    }
}

protocol AgentTool: Sendable {
    /// Wire name the model calls.
    var name: String { get }
    /// Model-facing description. Precise, opinionated, with when-to-use guidance.
    var description: String { get }
    /// JSON Schema for arguments.
    var parametersJSON: String { get }
    /// Baseline risk of the tool.
    var risk: ToolRisk { get }
    /// True when the tool can be safely executed in parallel with others.
    var isConcurrencySafe: Bool { get }

    /// Inspect decoded arguments and return an approval request when this
    /// specific call needs a human. Returning nil runs it unattended.
    func approvalRequest(for call: ToolCall) -> ApprovalRequest?

    /// Execute. Must never throw for expected failures — return
    /// `ToolResult.failure(...)` so the model can self-correct.
    func execute(call: ToolCall, context: ToolContext) async -> ToolResult

    var spec: ToolSpec { get }
}

extension AgentTool {
    var spec: ToolSpec {
        ToolSpec(name: name, description: description, parametersJSON: parametersJSON)
    }

    var isConcurrencySafe: Bool { true }

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? {
        guard risk >= .external else { return nil }
        return ApprovalRequest(
            toolName: name,
            title: "Approve “\(name)”",
            summary: "This action can affect external systems.",
            details: call.argumentsJSON,
            risk: risk
        )
    }
}

// MARK: - Registry

/// Holds all tools for a run and validates the model's call against schema.
actor ToolRegistry {

    private var tools: [String: AgentTool] = [:]

    init(tools: [AgentTool]) {
        for tool in tools { self.tools[tool.name] = tool }
    }

    func spec() -> [ToolSpec] {
        tools.values.map(\.spec).sorted { $0.name < $1.name }
    }

    func tool(named name: String) -> AgentTool? {
        tools[name]
    }

    func allNames() -> [String] {
        tools.keys.sorted()
    }

    func register(_ tool: AgentTool) {
        tools[tool.name] = tool
    }

    /// The default tool set. Tools that need secrets check them at execution
    /// time and return a helpful failure instead of crashing the run.
    static func makeDefault(
        secrets: KeychainManager,
        settings: AppSettings,
        media: BatchMediaProcessor,
        files: FileFactory,
        github: GitHubIPAService,
        browser: BrowserAutomationService
    ) -> ToolRegistry {
        ToolRegistry(tools: [
            WebSearchTool(secrets: secrets, settings: settings),
            BrowserTool(service: browser),
            CodeExecutionTool(secrets: secrets, settings: settings),
            MediaBatchTool(media: media),
            FileFactoryTool(factory: files, settings: settings),
            GitHubTool(service: github, settings: settings),
            RecallMemoryTool(settings: settings),
            MemoryTool(settings: settings)
        ])
    }
}

// MARK: - Argument decoding helpers

enum ToolArgs {
    static func string(_ call: ToolCall, _ key: String) -> String? {
        let value = call.argumentsDictionary[key]
        if let string = value as? String, !string.isEmpty { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func requiredString(_ call: ToolCall, _ key: String) throws -> String {
        guard let value = string(call, key) else {
            throw ToolArgError.missing(key, tool: call.name)
        }
        return value
    }

    static func int(_ call: ToolCall, _ key: String, default fallback: Int) -> Int {
        if let value = call.argumentsDictionary[key] as? Int { return value }
        if let value = call.argumentsDictionary[key] as? Double { return Int(value) }
        if let value = call.argumentsDictionary[key] as? String, let parsed = Int(value) { return parsed }
        return fallback
    }

    static func double(_ call: ToolCall, _ key: String, default fallback: Double) -> Double {
        if let value = call.argumentsDictionary[key] as? Double { return value }
        if let value = call.argumentsDictionary[key] as? Int { return Double(value) }
        if let value = call.argumentsDictionary[key] as? String, let parsed = Double(value) { return parsed }
        return fallback
    }

    static func bool(_ call: ToolCall, _ key: String, default fallback: Bool) -> Bool {
        if let value = call.argumentsDictionary[key] as? Bool { return value }
        if let value = call.argumentsDictionary[key] as? String {
            return ["true", "1", "yes", "y"].contains(value.lowercased())
        }
        if let value = call.argumentsDictionary[key] as? Int { return value != 0 }
        return fallback
    }

    static func stringArray(_ call: ToolCall, _ key: String) -> [String] {
        if let array = call.argumentsDictionary[key] as? [String] { return array }
        if let array = call.argumentsDictionary[key] as? [Any] {
            return array.compactMap { $0 as? String }
        }
        if let single = string(call, key) { return [single] }
        return []
    }

    static func objectArray(_ call: ToolCall, _ key: String) -> [[String: Any]] {
        call.argumentsDictionary[key] as? [[String: Any]] ?? []
    }

    static func dictionary(_ call: ToolCall, _ key: String) -> [String: Any] {
        call.argumentsDictionary[key] as? [String: Any] ?? [:]
    }
}

enum ToolArgError: LocalizedError {
    case missing(String, tool: String)

    var errorDescription: String? {
        switch self {
        case .missing(let key, let tool):
            return "Missing required argument “\(key)” for tool \(tool)."
        }
    }
}
