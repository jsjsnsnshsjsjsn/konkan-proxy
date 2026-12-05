//
//  ModelRouter.swift
//  ApexAgent
//
//  Chooses which model handles which phase, and falls back gracefully when a
//  model id is rejected by the provider (keys are often older than the docs).
//

import Foundation

struct RouteDecision: Sendable {
    var model: String
    var role: AgentModelRole
    var provider: LLMProvider
    var rationale: String
}

actor ModelRouter {

    private let settings: AppSettings
    private let secrets: KeychainManager
    /// Model ids already confirmed working this session.
    private var healthyModels: Set<String> = []
    /// Model ids the provider rejected, mapped to the replacement we chose.
    private var substitutions: [String: String] = [:]

    init(settings: AppSettings, secrets: KeychainManager = .shared) {
        self.settings = settings
        self.secrets = secrets
    }

    func route(_ role: AgentModelRole, messageCount: Int = 0, containsMedia: Bool = false) async -> RouteDecision {
        // AppSettings is @MainActor and this actor never blocks it with
        // synchronous work, so a direct read is both safe and cheap.
        let provider = settings.provider
        let hasCustom = await secrets.hasValue(for: .customLLM)

        // Multimodal work must go to a provider that actually eats video.
        if role == .multimodal && !provider.supportsVideoInline && provider != .custom && !hasCustom {
            return RouteDecision(
                model: provider.defaultMultimodalModel,
                role: role,
                provider: provider,
                rationale: "Video will be reduced to keyframes + transcript for \(provider.shortName)."
            )
        }

        var model = settings.model(for: role)
        if let replacement = substitutions[model] { model = replacement }

        // Long conversations drift toward the cheaper execution model unless the
        // role explicitly demands reasoning.
        if role == .planning && messageCount > 40 {
            model = settings.executionModel
        }

        return RouteDecision(
            model: model,
            role: role,
            provider: provider,
            rationale: rationale(role: role, model: model, containsMedia: containsMedia)
        )
    }

    private func rationale(role: AgentModelRole, model: String, containsMedia: Bool) -> String {
        switch role {
        case .planning:
            return "Heavy reasoning model for plan synthesis (\(model))."
        case .execution:
            return "Fast tool-calling model for the ReAct loop (\(model))."
        case .multimodal:
            return containsMedia
                ? "Multimodal model for batch media understanding (\(model))."
                : "Multimodal model (\(model))."
        case .summarization:
            return "Cheap summarizer for map-reduce compression (\(model))."
        }
    }

    /// Called when the provider rejects a model id. Returns the next candidate
    /// or nil if the list is exhausted.
    func fallback(for failedModel: String, provider: LLMProvider) -> String? {
        let candidates = provider.knownModelIDs.filter { $0 != failedModel && healthyModels.contains($0) == false }
        guard let next = candidates.first else { return nil }
        substitutions[failedModel] = next
        return next
    }

    func markHealthy(_ model: String) { healthyModels.insert(model) }

    func isHealthy(_ model: String) -> Bool { healthyModels.contains(model) }

    func resetSession() {
        healthyModels.removeAll()
        substitutions.removeAll()
    }
}

// MARK: - Pricing

/// Approximate published prices in USD per 1M tokens. Used only for the
/// pre-flight estimator and spend meter; the provider dashboard remains the
/// source of truth. Values are deliberately conservative (rounded up).
struct ModelPricing: Sendable {
    var inputPerMillion: Double
    var outputPerMillion: Double
    var cachedInputPerMillion: Double

    static func forModel(_ model: String) -> ModelPricing {
        let id = model.lowercased()

        if id.contains("haiku") {
            return ModelPricing(inputPerMillion: 1.0, outputPerMillion: 5.0, cachedInputPerMillion: 0.1)
        }
        if id.contains("opus") {
            return ModelPricing(inputPerMillion: 15.0, outputPerMillion: 75.0, cachedInputPerMillion: 1.5)
        }
        if id.contains("sonnet") {
            return ModelPricing(inputPerMillion: 3.0, outputPerMillion: 15.0, cachedInputPerMillion: 0.3)
        }
        if id.contains("deepseek-reasoner") || id.contains("r1") {
            return ModelPricing(inputPerMillion: 0.55, outputPerMillion: 2.19, cachedInputPerMillion: 0.14)
        }
        if id.contains("deepseek") {
            return ModelPricing(inputPerMillion: 0.27, outputPerMillion: 1.10, cachedInputPerMillion: 0.07)
        }
        if id.contains("gemini") && id.contains("flash-lite") {
            return ModelPricing(inputPerMillion: 0.10, outputPerMillion: 0.40, cachedInputPerMillion: 0.025)
        }
        if id.contains("gemini") && id.contains("flash") {
            return ModelPricing(inputPerMillion: 0.30, outputPerMillion: 2.50, cachedInputPerMillion: 0.075)
        }
        if id.contains("gemini") {
            return ModelPricing(inputPerMillion: 1.25, outputPerMillion: 10.0, cachedInputPerMillion: 0.31)
        }
        if id.contains("gpt-5-mini") || id.contains("gpt-4.1-mini") || id.contains("4o-mini") {
            return ModelPricing(inputPerMillion: 0.25, outputPerMillion: 2.0, cachedInputPerMillion: 0.03)
        }
        if id.contains("gpt-5") || id.contains("gpt-4.1") || id.contains("gpt-4o") {
            return ModelPricing(inputPerMillion: 2.50, outputPerMillion: 10.0, cachedInputPerMillion: 1.25)
        }
        // Unknown custom endpoint: assume mid-tier.
        return ModelPricing(inputPerMillion: 1.0, outputPerMillion: 4.0, cachedInputPerMillion: 0.25)
    }

    func cost(usage: TokenUsage) -> Double {
        let uncachedInput = max(0, usage.inputTokens - usage.cachedInputTokens)
        return (Double(uncachedInput) / 1_000_000) * inputPerMillion
            + (Double(usage.cachedInputTokens) / 1_000_000) * cachedInputPerMillion
            + (Double(usage.outputTokens) / 1_000_000) * outputPerMillion
    }
}

// MARK: - Token estimation

/// Media-aware token estimator. Formula choices mirror each vendor's published
/// media accounting closely enough for a pre-flight badge (which always shows
/// a range, never a false-precision number).
enum TokenEstimator {

    static func text(_ string: String) -> Int {
        // ~4 characters per token for English, ~2 for Arabic-script/Kurdish.
        let rtl = BidiText.containsRTLScript(string)
        let divisor = rtl ? 2.2 : 4.0
        return max(1, Int(Double(string.count) / divisor))
    }

    static func image(pixelWidth: Int, pixelHeight: Int) -> Int {
        // Anthropic-style: tokens ≈ (w*h)/750, clamped to a 1568px long edge.
        let longEdge = max(pixelWidth, pixelHeight)
        let scale = longEdge > 1568 ? 1568.0 / Double(longEdge) : 1.0
        let w = Double(pixelWidth) * scale
        let h = Double(pixelHeight) * scale
        return max(85, Int((w * h) / 750.0))
    }

    /// Video dominates cost. Gemini samples ~1 frame/second at low resolution
    /// (~258 tokens/frame). We estimate at 200 tokens/second as a floor.
    static func video(durationSeconds: Double, sampledFPS: Double = 1.0) -> Int {
        max(258, Int(durationSeconds * sampledFPS * 200))
    }

    static func audio(durationSeconds: Double) -> Int {
        Int(durationSeconds * 32)   // ~32 tokens/second
    }

    static func document(pageCount: Int) -> Int {
        max(200, pageCount * 750)
    }

    static func bytes(_ byteCount: Int64) -> Int {
        // For opaque binaries we fall back to a size-based heuristic
        // (~1 token per 1.5 KB once text-extracted).
        max(50, Int(byteCount / 1_500))
    }
}

// MARK: - Cost estimator

struct BatchEstimate: Sendable {
    var inputTokens: Int
    var outputTokens: Int
    var lowUSD: Double
    var highUSD: Double
    var breakdown: [String: Int]
    var notes: [String]

    var formattedRange: String {
        let low = String(format: "$%.3f", lowUSD)
        let high = String(format: "$%.2f", highUSD)
        return "\(low) – \(high)"
    }
}

enum CostEstimator {

    /// Estimates a batch run: images + videos + files, then accounts for
    /// map-reduce summarisation and the agent's own overhead.
    static func estimate(
        images: Int,
        videos: Int,
        averageVideoSeconds: Double,
        files: Int,
        averageFilePages: Int,
        model: String,
        iterations: Int = 6
    ) -> BatchEstimate {

        var breakdown: [String: Int] = [:]
        var notes: [String] = []

        let imageTokens = images * 1_100
        breakdown["images"] = imageTokens
        if images > 0 {
            notes.append("\(images) images × ~1.1k tokens (downscaled to 1568px edge).")
        }

        let videoTokens = Int(Double(videos) * averageVideoSeconds * 200)
        breakdown["videos"] = videoTokens
        if videos > 0 {
            notes.append("\(videos) videos × \(Int(averageVideoSeconds))s × ~200 tokens/s (1 fps sampling).")
        }

        let fileTokens = files * max(400, averageFilePages * 750)
        breakdown["files"] = fileTokens
        if files > 0 {
            notes.append("\(files) files × ~\(max(400, averageFilePages * 750)) tokens.")
        }

        // Map-reduce: every attachment gets one map pass, then a reduce pass.
        let mapPasses = max(1, Int(ceil(Double(images + videos + files) / 6.0)))
        let outputPerPass = 700
        let reduceTokens = mapPasses * 900
        let agentOverhead = iterations * 1_400

        let inputTokens = imageTokens + videoTokens + fileTokens + reduceTokens
        let outputTokens = mapPasses * outputPerPass + iterations * 600 + agentOverhead / 2

        let pricing = ModelPricing.forModel(model)
        let base = pricing.cost(usage: TokenUsage(inputTokens: inputTokens, outputTokens: outputTokens))

        return BatchEstimate(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            lowUSD: base * 0.75,
            highUSD: base * 1.6,
            breakdown: breakdown,
            notes: notes
        )
    }
}
