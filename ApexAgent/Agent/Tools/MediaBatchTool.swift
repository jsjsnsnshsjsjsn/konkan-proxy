//
//  MediaBatchTool.swift
//  ApexAgent
//
//  `analyze_media_batch` — the model-facing surface of BatchMediaProcessor.
//  Enforces the 30/15/10 ceilings and returns a synthesised briefing plus
//  per-item observations, never raw media.
//

import Foundation

struct MediaBatchTool: AgentTool {

    let name = "analyze_media_batch"
    let risk: ToolRisk = .read
    /// Media processing is heavy; run it alone so RAM stays predictable.
    let isConcurrencySafe = false

    private let media: BatchMediaProcessor

    init(media: BatchMediaProcessor) {
        self.media = media
    }

    let description = """
    Analyses the user's attached media in one memory-safe batch: up to 30 images, 15 videos, \
    and 10 documents (PDF/DOCX/XLSX/CSV/ZIP/audio/code). Large videos are streamed to the \
    Gemini File API or reduced to keyframes + transcript — never loaded into memory.

    Returns a merged briefing with per-attachment findings, cross-item patterns, and exact \
    numbers/quotes. Pass `attachment_ids` to process a specific subset (recommended for >20 items), \
    or omit to process everything still unprocessed. Call this once per batch; do not loop it per file.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "goal": {"type": "string", "description": "What to look for across the batch — the user's actual question. Be specific; this drives every per-item analysis."},
        "attachment_ids": {"type": "array", "items": {"type": "string"}, "description": "Subset of attachment ids to analyse. Omit for all."},
        "detail": {"type": "string", "enum": ["fast", "balanced", "exhaustive"], "description": "fast = 3 frames/video; balanced = 6 (default); exhaustive = 10 frames + deeper document extraction."},
        "focus": {"type": "string", "enum": ["auto", "text", "tables", "visual", "audio"], "description": "Optional hint to bias extraction."}
      },
      "required": ["goal"]
    }
    """

    // MARK: - Approval

    /// Cheap reads are automatic; a genuinely expensive run is confirmed via
    /// the pre-flight estimator in the UI, not a per-call sheet.
    func approvalRequest(for call: ToolCall) -> ApprovalRequest? { nil }

    // MARK: - Execute

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let goal = ToolArgs.string(call, "goal") ?? ""
        guard !goal.isEmpty else {
            return .failure("Missing goal", hint: "Describe what to find in the batch in `goal`.")
        }

        let ids = ToolArgs.stringArray(call, "attachment_ids")
        let detailRaw = ToolArgs.string(call, "detail") ?? "balanced"
        let detail = BatchMediaProcessor.Options.Detail(rawValue: detailRaw) ?? .balanced

        // Resolve attachments from the conversation cache.
        let all = await AttachmentCache.shared.all()
        let selected: [ConversationAttachment]
        if ids.isEmpty {
            selected = all
        } else {
            selected = all.filter { ids.contains($0.id) }
        }

        guard !selected.isEmpty else {
            return .failure(
                "No matching attachments found.",
                hint: "Available ids: \(all.map(\.id).joined(separator: ", ")). Omit attachment_ids to use all."
            )
        }

        if selected.imageCount > SharedConstants.maxImages
            || selected.videoCount > SharedConstants.maxVideos
            || selected.fileCount > SharedConstants.maxFiles {
            return .failure(
                "Batch exceeds hard limits (\(selected.imageCount) images / \(selected.videoCount) videos / \(selected.fileCount) files).",
                hint: "Select a subset with attachment_ids — at most \(SharedConstants.maxImages)/\(SharedConstants.maxVideos)/\(SharedConstants.maxFiles)."
            )
        }

        do {
            let report = try await media.process(
                attachments: selected,
                options: .init(goal: goal, detail: detail),
                context: context
            )

            var sections: [String] = []
            sections.append("BATCH: \(report.attachmentsProcessed) items · \(report.imageCount) images · \(report.videoCount) videos · \(report.fileCount) files · \(ByteCountFormatter.string(fromByteCount: report.totalBytes, countStyle: .file))")
            sections.append("PROCESSING TIME: \(String(format: "%.1f", report.duration))s")

            let failures = report.observations.filter { $0.error != nil }
            if !failures.isEmpty {
                sections.append("\nFAILED ITEMS:")
                for failure in failures {
                    sections.append("• \(failure.displayName): \(failure.error ?? "unknown error")")
                }
            }

            sections.append("\n## Merged briefing\n")
            sections.append(report.merged)

            sections.append("\n## Per-attachment notes")
            for (index, observation) in report.observations.enumerated() {
                sections.append("### \(index + 1). \(observation.displayName) [\(observation.kind.rawValue)]")
                sections.append(observation.error.map { "FAILED: \($0)" }
                                ?? String(observation.observation.prefix(1_200)))
            }

            // Argument order must follow ToolResult.init: displaySummary comes
            // before usage/usd.
            return ToolResult(
                content: sections.joined(separator: "\n"),
                isError: failures.count == report.observations.count && !report.observations.isEmpty,
                displaySummary: "Analysed \(report.attachmentsProcessed) items in \(Int(report.duration))s",
                usage: report.usage,
                usd: report.usd
            )
        } catch let error as BatchMediaProcessor.BudgetExceeded {
            return .failure(error.localizedDescription,
                            hint: "Ask the user which items matter most, or split into multiple batches.")
        } catch {
            return .failure("Batch analysis failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Attachment cache

/// The attachments of the active conversation, shared between the chat view
/// (which imports them) and the tool runtime (which needs them by id).
actor AttachmentCache {

    static let shared = AttachmentCache()

    private var attachments: [ConversationAttachment] = []

    func replace(with new: [ConversationAttachment]) {
        attachments = new
    }

    func append(_ items: [ConversationAttachment]) {
        attachments.append(contentsOf: items)
    }

    func all() -> [ConversationAttachment] { attachments }

    func remove(_ id: String) {
        attachments.removeAll { $0.id == id }
    }

    func clear() { attachments.removeAll() }
}
