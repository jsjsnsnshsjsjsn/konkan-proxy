//
//  MemoryStore.swift
//  ApexAgent
//
//  Hybrid recall: a hashed bag-of-words vector (fast, offline, no model call)
//  combined with keyword/BM25-ish scoring. This is deliberately *not* a neural
//  embedding: it must work in airplane mode, on-device, with zero downloads,
//  and it still retrieves well enough for preferences and project context.
//

import Foundation
import SwiftData
import NaturalLanguage

// MARK: - Vector bag

enum EmbeddingBag {

    static let dimension = 256

    private static let stopwords: Set<String> = [
        "the", "a", "an", "and", "or", "of", "to", "in", "is", "it", "for", "on",
        "with", "as", "at", "be", "this", "that", "from", "by", "are", "was",
        "ەم", "ئەو", "لە", "بۆ", "بە", "و", "کە", "دە", "بێ", "سەر"
    ]

    /// Deterministic hashed TF vector, L2-normalised. Same text ⇒ same vector,
    /// across launches, so persisted vectors stay valid.
    static func vector(for text: String) -> [Float] {
        var buckets = [Float](repeating: 0, count: dimension)
        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return buckets }

        for token in tokens {
            let hash = fnv1a(token)
            let index = Int(hash % UInt64(dimension))
            let sign: Float = (hash & 0x8000_0000) != 0 ? -1 : 1
            buckets[index] += sign
        }

        // Normalise so cosine == dot product.
        var norm: Float = 0
        for value in buckets { norm += value * value }
        norm = sqrt(norm)
        if norm > 0 {
            for i in buckets.indices { buckets[i] /= norm }
        }
        return buckets
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        for i in a.indices { dot += a[i] * b[i] }
        return dot
    }

    static func tokenize(_ text: String) -> [String] {
        let lower = text.lowercased()
        let tagger = NLTagger(tagSchemes: [.tokenType])
        tagger.string = lower
        var tokens: [String] = []

        tagger.enumerateTags(in: lower.startIndex..<lower.endIndex,
                             unit: .word,
                             scheme: .tokenType,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            let token = String(lower[range])
            if token.count > 1 && !stopwords.contains(token) {
                tokens.append(token)
            }
            return true
        }
        return tokens
    }

    private static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

// MARK: - Store

@MainActor
final class MemoryStore {

    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    // MARK: Write

    /// Deduplicates near-identical statements before inserting.
    @discardableResult
    func remember(_ content: String,
                  kind: MemoryKind,
                  importance: Double = 0.5,
                  source: String = "chat",
                  isPinned: Bool = false) -> MemoryRecord? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return nil }

        let candidateVector = EmbeddingBag.vector(for: trimmed)
        if let duplicate = try? context.fetch(FetchDescriptor<MemoryRecord>())
            .first(where: { EmbeddingBag.cosine($0.keywordVector, candidateVector) > 0.92 }) {
            duplicate.lastAccessedAt = Date()
            duplicate.importance = max(duplicate.importance, importance)
            try? context.save()
            return duplicate
        }

        let record = MemoryRecord(content: trimmed,
                                  kind: kind,
                                  importance: importance,
                                  source: source,
                                  isPinned: isPinned)
        context.insert(record)
        try? context.save()
        return record
    }

    // MARK: Read

    /// Ranked recall. Pinned records always surface; the rest are scored by
    /// vector similarity, keyword overlap, recency and access frequency.
    func recall(query: String, limit: Int = 8, kinds: [MemoryKind]? = nil) -> [MemoryRecord] {
        guard let all = try? context.fetch(FetchDescriptor<MemoryRecord>(
            sortBy: [SortDescriptor(\.importance, order: .reverse)]
        )) else { return [] }

        let filtered = kinds == nil ? all : all.filter { kinds!.contains($0.kind) }
        let queryVector = EmbeddingBag.vector(for: query)
        let queryTokens = Set(EmbeddingBag.tokenize(query))
        let now = Date()

        let scored: [(MemoryRecord, Double)] = filtered.map { record in
            let similarity = Double(EmbeddingBag.cosine(record.keywordVector, queryVector))
            let recordTokens = Set(EmbeddingBag.tokenize(record.content))
            let overlap = queryTokens.isEmpty ? 0 : Double(queryTokens.intersection(recordTokens).count) / Double(queryTokens.count)

            let ageDays = max(0.1, now.timeIntervalSince(record.lastAccessedAt) / 86_400)
            let recency = 1.0 / (1.0 + log10(ageDays + 1))
            let frequency = min(1.0, Double(record.accessCount) / 12.0)

            var score = similarity * 0.45 + overlap * 0.25 + recency * 0.12 + frequency * 0.08 + record.importance * 0.10
            if record.isPinned { score += 0.35 }
            return (record, score)
        }

        let results = scored
            .filter { $0.1 > 0.12 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map { pair -> MemoryRecord in
                pair.0.lastAccessedAt = Date()
                pair.0.accessCount += 1
                return pair.0
            }

        try? context.save()
        return Array(results)
    }

    /// Compact block injected into the system prompt each turn.
    func recallPromptBlock(query: String, budget: Int = 1_400) -> String {
        let records = recall(query: query, limit: 12)
        guard !records.isEmpty else { return "" }

        var lines: [String] = ["<memory>"]
        var used = 0
        for record in records {
            let line = "- [\(record.kind.displayName)] \(record.content)"
            if used + line.count > budget { break }
            lines.append(line)
            used += line.count
        }
        lines.append("</memory>")
        return lines.joined(separator: "\n")
    }

    func all() -> [MemoryRecord] {
        (try? context.fetch(FetchDescriptor<MemoryRecord>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        ))) ?? []
    }

    // MARK: Delete

    func forget(_ record: MemoryRecord) {
        context.delete(record)
        try? context.save()
    }

    func forgetAll() {
        for record in all() { context.delete(record) }
        try? context.save()
    }

    // MARK: Distillation

    /// Extracts durable facts from a finished turn without another model call.
    /// Conservative by design: only explicit, first-person or imperative
    /// statements become memories.
    func distill(userText: String, assistantText: String, conversationID: String) {
        let candidates = Self.extractCandidates(from: userText)
        for candidate in candidates {
            remember(candidate.text,
                     kind: candidate.kind,
                     importance: candidate.importance,
                     source: "chat:\(conversationID)")
        }
    }

    struct Candidate { var text: String; var kind: MemoryKind; var importance: Double }

    static func extractCandidates(from text: String) -> [Candidate] {
        var results: [Candidate] = []
        let sentences = text
            .replacingOccurrences(of: "\n", with: ". ")
            .components(separatedBy: CharacterSet(charactersIn: ".!?؟\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count > 12 && $0.count < 260 }

        let preferenceMarkers = ["i prefer", "i like", "always ", "never ", "دەمەوێت", "حەزم لە", "هەرگیز", "بەردەوام"]
        let factMarkers = ["my ", "we use", "our stack", "the repo", "project is", "پڕۆژەکە", "ڕیپۆ", "ناوی"]
        let procedureMarkers = ["step 1", "first, ", "then ", "workflow", "procedure", "ڕێنمایی"]

        for sentence in sentences {
            let lowered = sentence.lowercased()
            if preferenceMarkers.contains(where: { lowered.contains($0) }) {
                results.append(Candidate(text: sentence, kind: .preference, importance: 0.85))
            } else if procedureMarkers.contains(where: { lowered.contains($0) }) {
                results.append(Candidate(text: sentence, kind: .procedure, importance: 0.7))
            } else if factMarkers.contains(where: { lowered.contains($0) }) {
                results.append(Candidate(text: sentence, kind: .fact, importance: 0.6))
            }
        }
        return Array(results.prefix(6))
    }
}
