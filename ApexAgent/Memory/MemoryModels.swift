//
//  MemoryModels.swift
//  ApexAgent
//
//  SwiftData schema. Three stores:
//    • Conversation / StoredMessage — the chat transcript
//    • MemoryRecord                 — long-term recall (preferences, facts)
//    • ArtifactRecord               — generated files, mirrored to the vault
//    • SpendRecord                  — per-turn API spend for the budget meter
//

import Foundation
import SwiftData

// MARK: - Conversation

@Model
final class Conversation {
    @Attribute(.unique) var id: String
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var isPinned: Bool
    var languageCode: String
    var providerRaw: String
    var modelID: String

    @Relationship(deleteRule: .cascade, inverse: \StoredMessage.conversation)
    var messages: [StoredMessage] = []

    @Relationship(deleteRule: .cascade, inverse: \ArtifactRecord.conversation)
    var artifacts: [ArtifactRecord] = []

    init(id: String = UUID().uuidString,
         title: String = "New session",
         languageCode: String = "ckb",
         providerRaw: String = LLMProvider.anthropic.rawValue,
         modelID: String = "") {
        self.id = id
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
        self.isPinned = false
        self.languageCode = languageCode
        self.providerRaw = providerRaw
        self.modelID = modelID
    }

    var sortedMessages: [StoredMessage] {
        messages.sorted { $0.sequence < $1.sequence }
    }
}

// MARK: - Message

@Model
final class StoredMessage {
    @Attribute(.unique) var id: String
    var roleRaw: String
    var text: String
    var thinking: String
    var createdAt: Date
    /// Monotonic ordering; dates collide when streaming writes in bursts.
    var sequence: Int
    /// Human-readable tool transcript for this message (JSON array).
    var toolTraceJSON: String
    /// Approval / error surface.
    var statusRaw: String
    var conversation: Conversation?

    init(id: String = UUID().uuidString,
         role: ChatRole,
         text: String,
         thinking: String = "",
         sequence: Int,
         status: MessageStatus = .complete) {
        self.id = id
        self.roleRaw = role.rawValue
        self.text = text
        self.thinking = thinking
        self.createdAt = Date()
        self.sequence = sequence
        self.toolTraceJSON = "[]"
        self.statusRaw = status.rawValue
    }

    var role: ChatRole {
        get { ChatRole(rawValue: roleRaw) ?? .assistant }
        set { roleRaw = newValue.rawValue }
    }

    var status: MessageStatus {
        get { MessageStatus(rawValue: statusRaw) ?? .complete }
        set { statusRaw = newValue.rawValue }
    }
}

enum MessageStatus: String, Codable, Sendable {
    case streaming, complete, failed, awaitingApproval, cancelled
}

// MARK: - Long-term memory

@Model
final class MemoryRecord {
    @Attribute(.unique) var id: String
    /// Short, self-contained statement stored for recall.
    var content: String
    var kindRaw: String
    var createdAt: Date
    var lastAccessedAt: Date
    var accessCount: Int
    /// 0…1 heuristic importance, boosts recall ranking.
    var importance: Double
    /// Sparse keyword vector (hashed bag-of-words) for cosine recall.
    var keywordVector: [Float]
    var vectorDimension: Int
    /// Where this came from, e.g. "chat:<id>" or "user:explicit".
    var source: String
    var isPinned: Bool

    init(content: String,
         kind: MemoryKind,
         importance: Double = 0.5,
         source: String = "chat",
         isPinned: Bool = false) {
        self.id = UUID().uuidString
        self.content = content
        self.kindRaw = kind.rawValue
        self.createdAt = Date()
        self.lastAccessedAt = Date()
        self.accessCount = 0
        self.importance = importance
        self.source = source
        self.isPinned = isPinned
        let vector = EmbeddingBag.vector(for: content)
        self.keywordVector = vector
        self.vectorDimension = vector.count
    }

    var kind: MemoryKind {
        get { MemoryKind(rawValue: kindRaw) ?? .fact }
        set { kindRaw = newValue.rawValue }
    }
}

enum MemoryKind: String, Codable, CaseIterable, Sendable {
    case preference      // "user prefers Kurdish replies with English code"
    case fact            // project context, identities, URLs
    case procedure       // how the user likes something done
    case projectContext  // repo names, stack, deployment targets
    case fileReference   // where important artifacts live

    var displayName: String {
        switch self {
        case .preference: return "Preference"
        case .fact: return "Fact"
        case .procedure: return "Procedure"
        case .projectContext: return "Project"
        case .fileReference: return "File"
        }
    }

    var symbol: String {
        switch self {
        case .preference: return "heart.text.square"
        case .fact: return "lightbulb"
        case .procedure: return "list.bullet.rectangle"
        case .projectContext: return "folder.badge.gearshape"
        case .fileReference: return "doc.on.doc"
        }
    }
}

// MARK: - Artifacts

@Model
final class ArtifactRecord {
    @Attribute(.unique) var id: String
    var fileName: String
    var mimeType: String
    var byteCount: Int64
    /// Relative path inside the app-group Artifacts folder.
    var relativePath: String
    var createdAt: Date
    var kindRaw: String
    var isFavorite: Bool
    var previewText: String
    var conversation: Conversation?

    init(fileName: String,
         mimeType: String,
         byteCount: Int64,
         relativePath: String,
         kind: ArtifactKind,
         previewText: String = "") {
        self.id = UUID().uuidString
        self.fileName = fileName
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.relativePath = relativePath
        self.createdAt = Date()
        self.kindRaw = kind.rawValue
        self.isFavorite = false
        self.previewText = previewText
    }

    var kind: ArtifactKind {
        get { ArtifactKind(rawValue: kindRaw) ?? .other }
        set { kindRaw = newValue.rawValue }
    }

    var fileURL: URL? {
        SharedConstants.artifactURL?.appendingPathComponent(relativePath)
    }
}

enum ArtifactKind: String, Codable, CaseIterable, Sendable {
    case pdf, word, excel, powerpoint, zip, markdown, html, json, csv, code, image, video, ipa, other

    static func infer(from fileName: String, mimeType: String) -> ArtifactKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return .pdf
        case "docx", "doc": return .word
        case "xlsx", "xls", "csv": return ext == "csv" ? .csv : .excel
        case "pptx", "ppt": return .powerpoint
        case "zip", "tar", "gz": return .zip
        case "md", "markdown": return .markdown
        case "html", "htm": return .html
        case "json": return .json
        case "ipa": return .ipa
        case "png", "jpg", "jpeg", "heic", "webp", "gif": return .image
        case "mp4", "mov", "m4v", "webm": return .video
        case "swift", "py", "js", "ts", "tsx", "go", "rs", "java", "kt", "sh", "yml", "yaml":
            return .code
        default:
            if mimeType.hasPrefix("text/") { return .markdown }
            return .other
        }
    }

    var symbol: String {
        switch self {
        case .pdf: return "doc.richtext"
        case .word: return "doc.text"
        case .excel: return "tablecells"
        case .powerpoint: return "rectangle.on.rectangle"
        case .zip: return "archivebox"
        case .markdown: return "text.alignleft"
        case .html: return "globe"
        case .json: return "curlybraces"
        case .csv: return "tablecells.badge.ellipsis"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .video: return "video"
        case .ipa: return "app.badge.checkmark"
        case .other: return "doc"
        }
    }

    var tint: String {
        switch self {
        case .pdf: return "coral"
        case .word: return "teal"
        case .excel: return "success"
        case .powerpoint: return "amber"
        case .zip: return "violet"
        case .ipa: return "brass"
        case .image, .video: return "teal"
        default: return "neutral"
        }
    }
}

// MARK: - Spend

@Model
final class SpendRecord {
    @Attribute(.unique) var id: String
    var model: String
    var providerRaw: String
    var inputTokens: Int
    var outputTokens: Int
    var cachedTokens: Int
    var usd: Double
    var createdAt: Date
    var conversationID: String?
    /// Which agent phase incurred the spend.
    var phaseRaw: String

    init(model: String,
         provider: LLMProvider,
         usage: TokenUsage,
         usd: Double,
         phase: AgentModelRole,
         conversationID: String? = nil) {
        self.id = UUID().uuidString
        self.model = model
        self.providerRaw = provider.rawValue
        self.inputTokens = usage.inputTokens
        self.outputTokens = usage.outputTokens
        self.cachedTokens = usage.cachedInputTokens
        self.usd = usd
        self.createdAt = Date()
        self.conversationID = conversationID
        self.phaseRaw = phase.rawValue
    }

    static func monthToDate(_ records: [SpendRecord]) -> Double {
        let calendar = Calendar.current
        let now = Date()
        return records
            .filter { calendar.isDate($0.createdAt, equalTo: now, toGranularity: .month) }
            .reduce(0) { $0 + $1.usd }
    }

    static func today(_ records: [SpendRecord]) -> Double {
        let calendar = Calendar.current
        let now = Date()
        return records
            .filter { calendar.isDate($0.createdAt, inSameDayAs: now) }
            .reduce(0) { $0 + $1.usd }
    }
}
