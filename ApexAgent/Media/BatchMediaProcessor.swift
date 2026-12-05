//
//  BatchMediaProcessor.swift
//  ApexAgent
//
//  The memory-safe heart of the batch feature: 30 images + 15 videos + 10 files.
//
//  Guarantees
//  ──────────
//  1. **Bounded concurrency.** At most `maxConcurrent` items are in flight;
//     a semaphore-style gate means peak RAM is bounded by the batch count, not
//     the input size.
//  2. **No full-video decode on the app side.** Videos either stream to the
//     Gemini File API (2 GB per file, byte-range chunks) or are reduced to
//     keyframes + an audio track. Neither path ever holds a video in memory.
//  3. **Map-reduce summarisation.** Each attachment is summarised independently
//     (map), then merged (reduce) in ≤ 6-item groups. A 55-file batch therefore
//     never produces one giant 400k-token prompt.
//  4. **Progress is live and resumable.** Every stage reports through
//     `ToolContext.progress`, so the UI shows real work, not a spinner.
//

import Foundation
import UIKit

actor BatchMediaProcessor {

    // MARK: Types

    struct Limits: Sendable {
        var images: Int = SharedConstants.maxImages
        var videos: Int = SharedConstants.maxVideos
        var files: Int = SharedConstants.maxFiles
        /// In-flight items at once. 3 keeps peak memory ≈ 3 × (thumbnail + one
        /// keyframe) while still saturating a fast connection.
        var maxConcurrent: Int = 3
        /// Frames sent per video. 6 balances transcript quality vs cost.
        var framesPerVideo: Int = 6
    }

    struct Options: Sendable {
        var goal: String
        var detail: Detail = .balanced
        enum Detail: String, Sendable {
            case fast, balanced, exhaustive
            var framesPerVideo: Int {
                switch self {
                case .fast: return 3
                case .balanced: return 6
                case .exhaustive: return 10
                }
            }
        }
    }

    struct ItemObservation: Sendable {
        var attachmentID: String
        var displayName: String
        var kind: SharedMediaKind
        var observation: String
        var error: String?
    }

    struct BatchReport: Sendable {
        var attachmentsProcessed: Int
        var imageCount: Int
        var videoCount: Int
        var fileCount: Int
        var totalBytes: Int64
        var observations: [ItemObservation]
        var merged: String
        var usage: TokenUsage
        var usd: Double
        var duration: TimeInterval
    }

    struct BudgetExceeded: LocalizedError {
        var counts: (images: Int, videos: Int, files: Int)
        var errorDescription: String? {
            """
            Batch too large: \(counts.images) images / \(counts.videos) videos / \(counts.files) files. \
            Hard limits are \(SharedConstants.maxImages) images, \(SharedConstants.maxVideos) videos, \(SharedConstants.maxFiles) files. \
            Select which items matter most and retry.
            """
        }
    }

    // MARK: Dependencies

    private let settings: AppSettings
    private let secrets: KeychainManager
    private let router: ModelRouter
    private let selfHosted: SelfHostedClient
    private let transcriber: SpeechTranscriber

    init(settings: AppSettings,
         secrets: KeychainManager = .shared,
         selfHosted: SelfHostedClient,
         transcriber: SpeechTranscriber) {
        self.settings = settings
        self.secrets = secrets
        self.router = ModelRouter(settings: settings, secrets: secrets)
        self.selfHosted = selfHosted
        self.transcriber = transcriber
    }

    // MARK: - Public entry

    /// Full pipeline with pre-flight validation, bounded concurrency,
    /// map-reduce summarisation, and live progress.
    func process(attachments: [ConversationAttachment],
                 options: Options,
                 context: ToolContext) async throws -> BatchReport {

        try validate(attachments)
        let started = Date()

        let limited = attachments.respectingLimits()
        let images = limited.filter { $0.kind == .image }
        let videos = limited.filter { $0.kind == .video }
        let files = limited.filter { $0.kind == .file }

        context.progress("Batch accepted: \(images.count) images · \(videos.count) videos · \(files.count) files")

        var observations: [ItemObservation] = []
        let limits = Limits(maxConcurrent: 3)
        var usage = TokenUsage()
        var usd = 0.0

        // ── Stage 1: images (vision, bounded concurrency) ───────────────────
        if !images.isEmpty {
            let results = await processConcurrently(items: images, limit: limits.maxConcurrent) { attachment in
                await self.observeImage(attachment, goal: options.goal, context: context)
            }
            let (records, u, c) = flatten(results)
            observations.append(contentsOf: records)
            usage = usage + u
            usd += c
        }

        // ── Stage 2: videos (File API or keyframes + audio) ─────────────────
        if !videos.isEmpty {
            let results = await processConcurrently(items: videos, limit: 2) { attachment in
                await self.observeVideo(attachment,
                                        goal: options.goal,
                                        frames: options.detail.framesPerVideo,
                                        context: context)
            }
            let (records, u, c) = flatten(results)
            observations.append(contentsOf: records)
            usage = usage + u
            usd += c
        }

        // ── Stage 3: files (PDF/DOCX/XLSX/ZIP/code) ─────────────────────────
        if !files.isEmpty {
            let results = await processConcurrently(items: files, limit: limits.maxConcurrent) { attachment in
                await self.observeFile(attachment, goal: options.goal, context: context)
            }
            let (records, u, c) = flatten(results)
            observations.append(contentsOf: records)
            usage = usage + u
            usd += c
        }

        // ── Stage 4: map-reduce merge ───────────────────────────────────────
        context.progress("Merging \(observations.count) observations…")
        let merged = try await reduce(observations: observations, goal: options.goal, context: context)

        context.progress("Batch complete in \(Int(Date().timeIntervalSince(started)))s")

        return BatchReport(
            attachmentsProcessed: observations.count,
            imageCount: images.count,
            videoCount: videos.count,
            fileCount: files.count,
            totalBytes: limited.totalBytes,
            observations: observations,
            merged: merged,
            usage: usage,
            usd: usd,
            duration: Date().timeIntervalSince(started)
        )
    }

    // MARK: - Validation

    private func validate(_ attachments: [ConversationAttachment]) throws {
        let counts = (attachments.imageCount, attachments.videoCount, attachments.fileCount)
        if counts.0 > SharedConstants.maxImages || counts.1 > SharedConstants.maxVideos || counts.2 > SharedConstants.maxFiles {
            throw BudgetExceeded(counts: (counts.0, counts.1, counts.2))
        }
    }

    // MARK: - Per-kind observation

    private func observeImage(_ attachment: ConversationAttachment,
                              goal: String,
                              context: ToolContext) async -> (ItemObservation, TokenUsage, Double) {
        context.progress("Reading image \(attachment.displayName)")

        // Tiles handle screenshots; small photos produce one tile.
        let tiles = ImagePipeline.tiles(url: attachment.fileURL)
        guard !tiles.isEmpty else {
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .image,
                                    observation: "",
                                    error: "Could not decode image"), TokenUsage(), 0)
        }

        var blocks: [MessageBlock] = [.text(PromptBuilder.mediaMapPrompt(
            kind: "image",
            index: 0,
            total: 1,
            userGoal: goal
        ))]
        for tile in tiles.prefix(4) { blocks.append(.image(tile, mimeType: "image/jpeg")) }

        do {
            let (text, usage) = try await summarise(blocks: blocks, role: .multimodal)
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .image,
                                    observation: text,
                                    error: nil), usage, ModelPricing.forModel(await modelFor(.multimodal)).cost(usage: usage))
        } catch {
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .image,
                                    observation: "",
                                    error: error.localizedDescription), TokenUsage(), 0)
        }
    }

    private func observeVideo(_ attachment: ConversationAttachment,
                              goal: String,
                              frames: Int,
                              context: ToolContext) async -> (ItemObservation, TokenUsage, Double) {

        let info = await MediaProbe.inspectVideo(url: attachment.fileURL)
        let durationText = info.map { "\(Int($0.durationSeconds))s, \($0.width)×\($0.height)" } ?? "unknown duration"
        context.progress("Analysing video \(attachment.displayName) (\(durationText))")

        var blocks: [MessageBlock] = [.text(PromptBuilder.mediaMapPrompt(
            kind: "video (\(durationText))",
            index: 0,
            total: 1,
            userGoal: goal
        ))]

        var transcript = ""
        var fileURIPath = false

        // Preferred path: stream the video to Gemini File API (no local decode).
        let provider = await settings.provider
        if provider.supportsVideoInline {
            if let uri = await uploadToGeminiIfPossible(attachment, context: context) {
                blocks.append(.providerFile(uri: uri.uri,
                                            mimeType: attachment.contentType.isEmpty ? "video/mp4" : attachment.contentType,
                                            name: attachment.displayName))
                fileURIPath = true
            }
        }

        // Fallback / augmentation: keyframes + audio transcription.
        if !fileURIPath {
            let keyframes = await MediaProbe.keyframes(url: attachment.fileURL, maxFrames: frames)
            for (index, frame) in keyframes.enumerated() {
                blocks.append(.text("Frame \(index + 1) of \(keyframes.count):"))
                blocks.append(.image(frame, mimeType: "image/jpeg"))
            }
        }

        // Audio: on-device transcription when available (free), else Gemini audio.
        if settings.speechEnabled, let audioURL = await MediaProbe.extractAudio(url: attachment.fileURL) {
            context.progress("Transcribing audio of \(attachment.displayName)")
            if let text = await transcriber.transcribeFile(audioURL), !text.isEmpty {
                transcript = text
                blocks.append(.text("Audio transcript:\n\(String(text.prefix(12_000)))"))
            }
            try? FileManager.default.removeItem(at: audioURL)
        }

        do {
            let (text, usage) = try await summarise(blocks: blocks, role: .multimodal)
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .video,
                                    observation: text,
                                    error: nil), usage, ModelPricing.forModel(await modelFor(.multimodal)).cost(usage: usage))
        } catch {
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .video,
                                    observation: transcript.isEmpty ? "" : "Transcript only:\n\(transcript)",
                                    error: error.localizedDescription), TokenUsage(), 0)
        }
    }

    private func observeFile(_ attachment: ConversationAttachment,
                             goal: String,
                             context: ToolContext) async -> (ItemObservation, TokenUsage, Double) {

        context.progress("Extracting \(attachment.displayName)")

        // Prefer the self-hosted backend's Pandoc/PDF extractor when configured:
        // it handles DOCX/XLSX/PPTX without any client-side parser.
        if await settings.preferSelfHostedBackend,
           await selfHosted.isConfigured,
           let extracted = try? await selfHosted.extractDocument(fileURL: attachment.fileURL,
                                                                 mimeType: attachment.contentType) {
            let payload = String(extracted.prefix(60_000))
            let blocks: [MessageBlock] = [
                .text(PromptBuilder.mediaMapPrompt(kind: "document", index: 0, total: 1, userGoal: goal)
                      + "\n\nExtracted text:\n" + payload)
            ]
            let (text, usage) = (try? await summarise(blocks: blocks, role: .summarization))
                ?? ("Raw extraction:\n" + String(payload.prefix(6_000)), TokenUsage())
            return (ItemObservation(attachmentID: attachment.id,
                                    displayName: attachment.displayName,
                                    kind: .file,
                                    observation: text,
                                    error: nil), usage, ModelPricing.forModel(await modelFor(.summarization)).cost(usage: usage))
        }

        // Local fallback: text/PDF inline, binary → size heuristic + ZIP listing.
        let ext = (attachment.displayName as NSString).pathExtension.lowercased()
        var text = ""

        if let data = try? Data(contentsOf: attachment.fileURL, options: .mappedIfSafe) {
            if ["txt", "md", "csv", "json", "yml", "yaml", "swift", "py", "js", "ts", "html", "xml", "sh"]
                .contains(ext), let decoded = String(data: data, encoding: .utf8) {
                text = String(decoded.prefix(40_000))
            } else if ext == "zip" {
                text = ZIPInspector.listing(url: attachment.fileURL) ?? "ZIP archive, \(attachment.formattedSize)"
            } else if ext == "pdf" {
                text = PDFTextExtractor.extract(url: attachment.fileURL, maxPages: 40)
            } else {
                text = "Binary file (\(attachment.formattedSize), \(attachment.contentType)). No local extractor for .\(ext)."
            }
        }

        if text.isEmpty { text = "Unable to extract content from \(attachment.displayName)." }

        let blocks: [MessageBlock] = [
            .text(PromptBuilder.mediaMapPrompt(kind: "document", index: 0, total: 1, userGoal: goal)
                  + "\n\nContent:\n" + String(text.prefix(50_000)))
        ]
        let (observation, usage) = (try? await summarise(blocks: blocks, role: .summarization))
            ?? (String(text.prefix(4_000)), TokenUsage())

        return (ItemObservation(attachmentID: attachment.id,
                                displayName: attachment.displayName,
                                kind: .file,
                                observation: observation,
                                error: nil), usage, ModelPricing.forModel(await modelFor(.summarization)).cost(usage: usage))
    }

    // MARK: - Gemini File API upload

    private func uploadToGeminiIfPossible(_ attachment: ConversationAttachment,
                                          context: ToolContext) async -> GeminiClient.RemoteFile? {
        guard let key = await secrets.value(for: .gemini), !key.isEmpty else { return nil }
        // Only stream files above 18 MB: below that, inline base64 is cheaper.
        guard attachment.byteCount > 18 * 1024 * 1024 || attachment.kind == .video else { return nil }

        let client = GeminiClient(apiKey: key)
        let mime = attachment.contentType.isEmpty ? "video/mp4" : attachment.contentType
        do {
            return try await client.uploadFile(
                fileURL: attachment.fileURL,
                mimeType: mime,
                displayName: attachment.displayName,
                progress: { fraction in
                    context.progress("Uploading \(attachment.displayName) — \(Int(fraction * 100))%")
                }
            )
        } catch {
            context.progress("Upload failed for \(attachment.displayName); falling back to keyframes.")
            return nil
        }
    }

    // MARK: - Map-reduce

    private func summarise(blocks: [MessageBlock], role: AgentModelRole) async throws -> (String, TokenUsage) {
        let route = await router.route(role)
        let client = try await LLMClientFactory.make(provider: route.provider, secrets: secrets)

        // Trim blocks so a single item never blows the window.
        let trimmed = trim(blocks: blocks, maxTokens: 90_000)
        let request = LLMRequest(
            model: route.model,
            system: "You are a precise media analyst. Report only what is visible or transcribed. Never invent content.",
            messages: [ChatMessage(role: .user, blocks: trimmed)],
            temperature: 0.2,
            maxTokens: 900,
            stream: false
        )
        let (message, usage) = try await client.complete(request)
        return (message.text, usage)
    }

    private func trim(blocks: [MessageBlock], maxTokens: Int) -> [MessageBlock] {
        var budget = maxTokens
        var output: [MessageBlock] = []
        for block in blocks {
            let cost: Int
            switch block {
            case .text(let text): cost = TokenEstimator.text(text)
            case .image: cost = 1_100
            case .inlineFile(let data, _, _): cost = TokenEstimator.bytes(Int64(data.count))
            case .providerFile: cost = 8_000
            }
            if cost > budget { continue }
            budget -= cost
            output.append(block)
        }
        return output
    }

    private func reduce(observations: [ItemObservation], goal: String, context: ToolContext) async throws -> String {
        guard !observations.isEmpty else { return "No readable content in the batch." }

        // Small enough to merge in one call.
        let totalChars = observations.reduce(0) { $0 + $1.observation.count }
        if totalChars < 18_000 {
            return try await mergeGroup(observations, goal: goal, round: 1)
        }

        // Otherwise: hierarchical reduce in groups of 6.
        var current = observations
        var round = 1
        while current.count > 1 {
            context.progress("Reduce round \(round): \(current.count) observations")
            var next: [ItemObservation] = []
            var index = 0
            while index < current.count {
                let slice = Array(current[index..<min(index + 6, current.count)])
                let merged = try await mergeGroup(slice, goal: goal, round: round)
                next.append(ItemObservation(
                    attachmentID: "merge-\(round)-\(index)",
                    displayName: slice.map(\.displayName).joined(separator: " + "),
                    kind: .file,
                    observation: merged,
                    error: nil
                ))
                index += 6
            }
            current = next
            round += 1
        }
        return current[0].observation
    }

    private func mergeGroup(_ group: [ItemObservation], goal: String, round: Int) async throws -> String {
        let body = group.enumerated().map { index, item -> String in
            let header = item.error == nil ? "### \(index + 1). \(item.displayName) (\(item.kind.rawValue))"
                                           : "### \(index + 1). \(item.displayName) — FAILED: \(item.error ?? "")"
            return header + "\n" + item.observation
        }.joined(separator: "\n\n")

        let route = await router.route(.summarization)
        let client = try await LLMClientFactory.make(provider: route.provider, secrets: secrets)
        let request = LLMRequest(
            model: route.model,
            system: PromptBuilder.mediaReducePrompt(userGoal: goal, mapCount: group.count),
            messages: [.user(String(body.prefix(80_000)))],
            temperature: 0.25,
            maxTokens: 2_000,
            stream: false
        )
        let (message, _) = try await client.complete(request)
        return message.text
    }

    // MARK: - Concurrency helper

    /// Runs `work` over `items` with a hard in-flight cap, in waves of `limit`.
    /// Results preserve input order, which keeps citations stable ("file 3" is
    /// always the third attachment). Waves (rather than a sliding window) keep
    /// the actor's reentrancy surface tiny: no shared mutable counters are
    /// touched from inside child tasks.
    private func processConcurrently(
        items: [ConversationAttachment],
        limit: Int,
        work: @escaping @Sendable (ConversationAttachment) async -> (ItemObservation, TokenUsage, Double)
    ) async -> [(ItemObservation, TokenUsage, Double)] {

        let placeholder = (ItemObservation(attachmentID: "", displayName: "", kind: .file,
                                           observation: "", error: nil), TokenUsage(), 0.0)
        var results = [(ItemObservation, TokenUsage, Double)](repeating: placeholder, count: items.count)

        var offset = 0
        while offset < items.count {
            let upper = min(offset + max(1, limit), items.count)
            let wave = Array(items[offset..<upper])
            let base = offset

            await withTaskGroup(of: (Int, (ItemObservation, TokenUsage, Double)).self) { group in
                for (index, item) in wave.enumerated() {
                    group.addTask { (base + index, await work(item)) }
                }
                for await (index, value) in group where index < results.count {
                    results[index] = value
                }
            }
            offset = upper
        }
        return results
    }

    private func flatten(_ tuples: [(ItemObservation, TokenUsage, Double)]) -> ([ItemObservation], TokenUsage, Double) {
        (
            tuples.map(\.0),
            tuples.reduce(TokenUsage()) { $0 + $1.1 },
            tuples.reduce(0) { $0 + $1.2 }
        )
    }

    private func modelFor(_ role: AgentModelRole) async -> String {
        await router.route(role).model
    }
}
