//
//  AgentTypes.swift
//  ApexAgent
//
//  The vocabulary of the agent runtime: plans, steps, approvals, events.
//

import Foundation

// MARK: - Plan

struct AgentPlan: Sendable, Identifiable, Codable {
    var id: String
    var title: String
    var steps: [PlanStep]
    var estimatedIterations: Int
    var riskLevel: RiskLevel
    var createdAt: Date

    init(id: String = UUID().uuidString,
         title: String,
         steps: [PlanStep],
         estimatedIterations: Int = 6,
         riskLevel: RiskLevel = .safe) {
        self.id = id
        self.title = title
        self.steps = steps
        self.estimatedIterations = estimatedIterations
        self.riskLevel = riskLevel
        self.createdAt = Date()
    }

    var completedCount: Int { steps.filter { $0.status == .done }.count }

    var progress: Double {
        guard !steps.isEmpty else { return 0 }
        return Double(completedCount) / Double(steps.count)
    }
}

struct PlanStep: Sendable, Identifiable, Codable, Equatable {
    enum Status: String, Sendable, Codable {
        case pending, active, done, failed, skipped
    }

    var id: String
    var order: Int
    var summary: String
    /// Tool the step is expected to use, for UI affordance only.
    var expectedTool: String?
    var status: Status
    var startedAt: Date?
    var finishedAt: Date?

    init(order: Int, summary: String, expectedTool: String? = nil) {
        self.id = UUID().uuidString
        self.order = order
        self.summary = summary
        self.expectedTool = expectedTool
        self.status = .pending
    }
}

enum RiskLevel: String, Sendable, Codable, CaseIterable {
    case safe, elevated, destructive

    var displayName: String {
        switch self {
        case .safe: return "Safe"
        case .elevated: return "Needs review"
        case .destructive: return "High impact"
        }
    }
}

// MARK: - Tool metadata

/// Classifies what a tool can touch. Drives the human-in-the-loop gate: any
/// tool whose effective risk is ≥ .elevated, or that is invoked on a
/// destructive path (form submit, push to main, purchase, delete), must pause.
enum ToolRisk: Int, Sendable, Comparable {
    case read = 0        // pure reads: search, fetch, inspect
    case write = 1       // creates files, commits to non-main branches
    case external = 2    // submits forms, posts to third parties, paid calls
    case destructive = 3 // deletes, force-pushes to main, spends money

    static func < (lhs: ToolRisk, rhs: ToolRisk) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .read: return "Read-only"
        case .write: return "Creates data"
        case .external: return "External side effect"
        case .destructive: return "Destructive"
        }
    }
}

// MARK: - Approval

struct ApprovalRequest: Sendable, Identifiable, Equatable {
    var id: String
    var toolName: String
    var title: String
    /// One-line "what will happen".
    var summary: String
    /// Exact payload that will be sent, pretty-printed for the sheet.
    var details: String
    var risk: ToolRisk
    /// Named target (URL, repo, file path) so the user sees the blast radius.
    var target: String?
    /// Optional cost preview for paid actions.
    var estimatedUSD: Double?
    var createdAt: Date

    init(id: String = UUID().uuidString,
         toolName: String,
         title: String,
         summary: String,
         details: String,
         risk: ToolRisk,
         target: String? = nil,
         estimatedUSD: Double? = nil) {
        self.id = id
        self.toolName = toolName
        self.title = title
        self.summary = summary
        self.details = details
        self.risk = risk
        self.target = target
        self.estimatedUSD = estimatedUSD
        self.createdAt = Date()
    }
}

enum ApprovalDecision: Sendable {
    case approved
    case denied(reason: String?)
}

// MARK: - Tool result

struct ToolResult: Sendable {
    /// Model-facing payload. Keep it compact and factual.
    var content: String
    var isError: Bool
    /// Files created by the tool; the UI renders rich artifact cards for these.
    var artifacts: [ToolArtifact]
    /// Optional live-view payloads (browser screenshots, terminal frames).
    var liveUpdate: LiveUpdate?
    /// Short human-readable line rendered in the activity feed.
    var displaySummary: String
    /// Token-ish cost metadata for the spend meter.
    var usage: TokenUsage?
    var usd: Double?

    init(content: String,
         isError: Bool = false,
         artifacts: [ToolArtifact] = [],
         liveUpdate: LiveUpdate? = nil,
         displaySummary: String = "",
         usage: TokenUsage? = nil,
         usd: Double? = nil) {
        self.content = content
        self.isError = isError
        self.artifacts = artifacts
        self.liveUpdate = liveUpdate
        self.displaySummary = displaySummary.isEmpty ? content.prefix(120).description : displaySummary
        self.usage = usage
        self.usd = usd
    }

    static func failure(_ message: String, hint: String? = nil) -> ToolResult {
        var text = "ERROR: \(message)"
        if let hint { text += "\nHINT: \(hint)" }
        return ToolResult(content: text, isError: true, displaySummary: message)
    }
}

struct ToolArtifact: Sendable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var fileName: String
    var mimeType: String
    var localURL: URL?
    var byteCount: Int64
    var kind: ArtifactKind
}

// MARK: - Live workspace updates

/// Pushed to the Live Workspace tabs while a task is running.
struct LiveUpdate: Sendable {
    enum Kind: Sendable {
        case terminal(text: String, stream: TerminalStream)
        case browserScreenshot(Data, url: String, action: String)
        case browserState(url: String, title: String)
        case toolActivity(tool: String, detail: String)
    }
    var kind: Kind
    var timestamp: Date = Date()
}

enum TerminalStream: String, Sendable {
    case stdout, stderr, system
}

// MARK: - Runtime events

/// Everything the AgentEngine publishes to the UI. It is the single source of
/// truth for Chat, Plan rail, Live Terminal, Live Browser and the approval sheet.
enum AgentEvent: Sendable {
    case started(plan: AgentPlan?)
    case planUpdated(AgentPlan)
    case thought(String)
    case assistantTextDelta(String)
    case toolWillRun(name: String, arguments: String)
    case toolDidRun(name: String, result: ToolResult)
    case approvalRequested(ApprovalRequest)
    case approvalResolved(id: String, approved: Bool)
    case usage(TokenUsage, model: String)
    case warning(String)
    case finished(summary: String?)
    case failed(String)
    case cancelled
}

// MARK: - Agent state

enum AgentRunState: Sendable, Equatable {
    case idle
    case planning
    case running(iteration: Int)
    case awaitingApproval(String)
    case finished
    case failed(String)
    case cancelled

    var isActive: Bool {
        switch self {
        case .idle, .finished, .failed, .cancelled: return false
        case .planning, .running, .awaitingApproval: return true
        }
    }

    /// `awaitingApproval` carries a request id, so a plain `==` check does not
    /// compile — this is the readable equivalent.
    var isAwaitingApproval: Bool {
        if case .awaitingApproval = self { return true }
        return false
    }

    /// Stable identifier written into the shared `RunSnapshot`. Must stay in
    /// sync with `RunSnapshot.phaseLabel` (Shared/RunSnapshot.swift).
    var phase: String {
        switch self {
        case .idle: return "idle"
        case .planning: return "planning"
        case .running: return "running"
        case .awaitingApproval: return "awaitingApproval"
        case .finished: return "finished"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .planning: return "Planning"
        case .running(let iteration): return "Working · step \(iteration)"
        case .awaitingApproval: return "Awaiting your approval"
        case .finished: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}
