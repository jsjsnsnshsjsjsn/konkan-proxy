//
//  AgentEngine.swift
//  ApexAgent
//
//  The orchestrator: plan → ReAct loop → approval gate → tool execution →
//  self-correction → final answer.
//
//  Design invariants
//  ─────────────────
//  1. Single writer: `history` is only mutated inside the run task, so no locks
//     are needed for conversation integrity.
//  2. Events are published through one AsyncStream the UI renders; the engine
//     never touches SwiftUI state directly.
//  3. Every tool result — success or failure — is fed back to the model. That is
//     what makes self-correction work.
//  4. The loop can never exceed `maxIterations`, and every exit path emits
//     exactly one terminal event.
//

import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class AgentEngine {

    // MARK: Published state (read by SwiftUI)

    private(set) var state: AgentRunState = .idle
    private(set) var plan: AgentPlan?
    private(set) var streamingText: String = ""
    private(set) var thinkingText: String = ""
    private(set) var activity: [ToolActivity] = []
    private(set) var pendingApproval: ApprovalRequest?
    private(set) var lastUsage: TokenUsage = TokenUsage()
    private(set) var lastModel: String = ""
    private(set) var cumulativeUSD: Double = 0
    private(set) var warnings: [String] = []

    /// Live terminal / browser surfaces for the workspace tabs.
    private(set) var terminalLines: [TerminalLine] = []
    private(set) var browserFrames: [BrowserFrame] = []

    // MARK: Dependencies

    private let settings: AppSettings
    private let secrets: KeychainManager
    private let router: ModelRouter
    private let gate = ApprovalGate()

    private let media: BatchMediaProcessor
    private let files: FileFactory
    private let github: GitHubIPAService
    private let browser: BrowserAutomationService
    private var memory: MemoryStore?

    /// Called after every billable turn so `SpendLedger` can persist it.
    var onSpend: (@MainActor (String, LLMProvider, TokenUsage, AgentModelRole, String) -> Void)?

    private var registry: ToolRegistry?
    private var client: LLMClient?
    private var runTask: Task<Void, Never>?
    private var history: [ChatMessage] = []
    /// Snapshot of the artifact count, refreshed when a run publishes state
    /// (FileFactory is an actor, so it cannot be read synchronously).
    private var recentArtifactCount = 0

    // MARK: Types

    struct ToolActivity: Identifiable, Sendable {
        enum Phase: String, Sendable { case running, success, failure, denied, awaiting }
        var id: String
        var toolName: String
        var summary: String
        var detail: String
        var phase: Phase
        var startedAt: Date
        var finishedAt: Date?
        var duration: TimeInterval? {
            finishedAt.map { $0.timeIntervalSince(startedAt) }
        }
    }

    struct TerminalLine: Identifiable, Sendable {
        var id = UUID()
        var text: String
        var stream: TerminalStream
        var timestamp = Date()
    }

    struct BrowserFrame: Identifiable, Sendable {
        var id = UUID()
        var image: Data
        var url: String
        var action: String
        var timestamp = Date()
    }

    /// The long-term memory store, attached once the model container exists.
    var memoryStore: MemoryStore? { memory }

    func attachMemory(_ store: MemoryStore) {
        memory = store
    }

    // MARK: Init

    init(settings: AppSettings,
         secrets: KeychainManager,
         memory: MemoryStore?,
         media: BatchMediaProcessor,
         files: FileFactory,
         github: GitHubIPAService,
         browser: BrowserAutomationService) {
        self.settings = settings
        self.secrets = secrets
        self.memory = memory
        self.media = media
        self.files = files
        self.github = github
        self.browser = browser
        self.router = ModelRouter(settings: settings, secrets: secrets)
    }

    // MARK: - Public API

    /// Starts a run. `attachments` are already-imported conversation files.
    func start(prompt: String,
               attachments: [ConversationAttachment],
               history pastMessages: [ChatMessage],
               conversationID: String) {

        guard !state.isActive else { return }

        reset()
        history = pastMessages
        runTask = Task { [weak self] in
            await self?.run(prompt: prompt,
                            attachments: attachments,
                            conversationID: conversationID)
        }
    }

    /// Called from the background processing task. If a run was interrupted
    /// (the app was suspended or jetsammed mid-flight) the persisted state is
    /// cleared so the conversation is not stuck showing "running", and the user
    /// is told the run stopped instead of silently losing it.
    func resumeIfInterrupted() async {
        guard let snapshot = RunSnapshot.read(), snapshot.isActive else { return }
        RunSnapshot.clear()
        guard !state.isActive else { return }
        state = .failed("The previous run was interrupted before it finished. Send the request again to continue.")
        appendTerminal("Run interrupted while ApexAgent was suspended.", stream: .system)
        NotificationScheduler.notifyCompletion(
            title: "ApexAgent",
            body: "The previous run stopped when the app was suspended."
        )
    }

    func cancel(reason: String = "Cancelled by user") {
        state = .cancelled
        runTask?.cancel()
        runTask = nil
        Task { await gate.cancelAll(reason: reason) }
        Task { await browser.close() }
    }

    func resolveApproval(id: String, approved: Bool, reason: String? = nil) {
        guard pendingApproval?.id == id else { return }
        pendingApproval = nil
        state = .running(iteration: currentIteration)
        Haptics.impact(approved ? .medium : .rigid)
        Task { await gate.resolve(id: id, decision: approved ? .approved : .denied(reason: reason)) }
    }

    // MARK: - Run

    private var currentIteration = 0

    private func run(prompt: String, attachments: [ConversationAttachment], conversationID: String) async {
        do {
            // 0. Build tools + client.
            let registry = ToolRegistry.makeDefault(
                secrets: secrets, settings: settings, media: media,
                files: files, github: github, browser: browser
            )
            self.registry = registry
            let toolSpecs = await registry.spec()
            let toolNames = await registry.allNames()

            let provider = await MainActor.run { settings.provider }
            let client = try await LLMClientFactory.make(provider: provider, secrets: secrets)
            self.client = client

            // 1. Plan.
            state = .planning
            var plan = await makePlan(prompt: prompt, attachments: attachments)
            if let first = plan.steps.firstIndex(where: { $0.status == .pending }) {
                plan.steps[first].status = .active
                plan.steps[first].startedAt = Date()
            }
            self.plan = plan

            // 2. Build the working message list.
            let attachmentBlock = AttachmentFormatter.promptBlock(for: attachments)
            var userBlocks: [MessageBlock] = [.text(prompt + (attachmentBlock.isEmpty ? "" : "\n\n" + attachmentBlock))]
            userBlocks.append(contentsOf: AttachmentFormatter.inlineBlocks(for: attachments, maxInlineImages: 12))

            if !attachments.isEmpty {
                // The media tool needs the registry to reach the processor; the
                // attachment ids are listed in the prompt block above.
                appendTerminal("Attached \(attachments.count) item(s) · images \(attachments.imageCount)/\(SharedConstants.maxImages) · videos \(attachments.videoCount)/\(SharedConstants.maxVideos) · files \(attachments.fileCount)/\(SharedConstants.maxFiles)", stream: .system)
            }

            history.append(ChatMessage(role: .user, blocks: userBlocks))

            // 3. System prompt with recalled memory.
            let memoryBlock = memory?.recallPromptBlock(query: prompt) ?? ""
            let system = PromptBuilder.agentSystemPrompt(
                language: settings.appLanguage,
                workspaceSummary: workspaceSummary(attachments: attachments),
                memoryBlock: memoryBlock,
                toolNames: toolNames
            )

            // 4. ReAct loop.
            var iteration = 0
            let maxIterations = max(3, settings.maxIterations)
            var finalSummary: String?

            while iteration < maxIterations {
                try Task.checkCancellation()
                iteration += 1
                currentIteration = iteration
                state = .running(iteration: iteration)

                let route = await router.route(.execution,
                                               messageCount: history.count,
                                               containsMedia: !attachments.isEmpty)

                let request = LLMRequest(
                    model: route.model,
                    system: system,
                    messages: compacted(history),
                    tools: toolSpecs,
                    temperature: settings.temperature,
                    maxTokens: 8_192,
                    stream: settings.enableStreaming
                )

                streamingText = ""
                thinkingText = ""

                let turn = try await streamTurn(request: request, model: route.model)

                lastModel = route.model
                lastUsage = lastUsage + turn.usage
                cumulativeUSD += ModelPricing.forModel(route.model).cost(usage: turn.usage)
                onSpend?(route.model, route.provider, turn.usage, .execution, conversationID)
                await router.markHealthy(route.model)

                // Append the assistant turn (text + tool calls).
                let assistantMessage = turn.message
                history.append(assistantMessage)

                // No tool calls ⇒ this is the final answer.
                if assistantMessage.toolCalls.isEmpty {
                    finalSummary = assistantMessage.text
                    state = .finished
                    appendTerminal("Run complete after \(iteration) iteration(s).", stream: .system)
                    Haptics.success()
                    distillMemory(prompt: prompt, answer: assistantMessage.text, conversationID: conversationID)
                    break
                }

                // Execute tools (parallel when safe).
                let results = await executeTools(assistantMessage.toolCalls, conversationID: conversationID)
                history.append(contentsOf: results)

                // Feed failures back with an explicit correction instruction.
                if results.contains(where: \.isToolError) {
                    let hint = ChatMessage.system(
                        "One or more tools failed. Diagnose the error text, change your approach, and continue. Do not repeat the same failing call verbatim."
                    )
                    history.append(hint)
                }

                // Context pressure: compress older turns before we blow the window.
                if estimatedInputTokens(history) > 120_000 {
                    await compressHistory()
                }

                if iteration >= maxIterations { break }
            }

            if state == .running(iteration: currentIteration) {
                // Iteration cap hit without a final answer.
                state = .finished
                let note = "Reached the \(maxIterations)-step limit. Deliverables produced so far are in Files."
                warnings.append(note)
                appendTerminal(note, stream: .system)
                finalSummary = streamingText
            }

            // FileFactory is an actor; resolve its artifact list once, here,
            // instead of inside the synchronous commit path.
            commitConversation(conversationID: conversationID,
                               prompt: prompt,
                               answer: finalSummary ?? streamingText,
                               attachments: attachments,
                               artifacts: await files.recentArtifacts)

        } catch is CancellationError {
            state = .cancelled
            appendTerminal("Run cancelled.", stream: .system)
        } catch let error as LLMError {
            await handleLLMFailure(error, conversationID: conversationID)
        } catch {
            state = .failed(error.localizedDescription)
            appendTerminal("Fatal: \(error.localizedDescription)", stream: .stderr)
            Haptics.error()
        }
        await browser.close()
        publishSnapshot()
        NotificationCenter.default.post(name: .apexRunFinished, object: nil)
    }

    // MARK: - Planning

    private func makePlan(prompt: String, attachments: [ConversationAttachment]) async -> AgentPlan {
        let attachmentSummary = AttachmentFormatter.planningSummary(for: attachments)
        let route = await router.route(.planning)

        do {
            let client = try await LLMClientFactory.make(provider: route.provider, secrets: secrets)
            let request = LLMRequest(
                model: route.model,
                system: PromptBuilder.planningPrompt(language: settings.appLanguage,
                                                     attachmentSummary: attachmentSummary),
                messages: [.user(prompt)],
                temperature: 0.2,
                maxTokens: 1_200,
                stream: false
            )
            let (message, usage) = try await client.complete(request)
            lastUsage = lastUsage + usage
            cumulativeUSD += ModelPricing.forModel(route.model).cost(usage: usage)

            if let decoded = PlanDecoder.decode(message.text) {
                appendTerminal("Plan: \(decoded.title) — \(decoded.steps.count) steps, risk \(decoded.riskLevel.rawValue).", stream: .system)
                return decoded
            }
        } catch {
            appendTerminal("Planner unavailable (\(error.localizedDescription)); continuing with a direct execution loop.", stream: .system)
            warnings.append("Plan synthesis skipped: \(error.localizedDescription)")
        }

        // Fallback plan keeps the UI coherent when planning fails.
        return AgentPlan(
            title: prompt.prefix(60).description,
            steps: [
                PlanStep(order: 0, summary: "Gather context with tools", expectedTool: attachments.isEmpty ? "web_search_deep" : "analyze_media_batch"),
                PlanStep(order: 1, summary: "Produce the deliverable", expectedTool: "create_file"),
                PlanStep(order: 2, summary: "Verify and summarise", expectedTool: nil)
            ],
            estimatedIterations: 4
        )
    }

    // MARK: - Streaming a turn

    private struct Turn {
        var message: ChatMessage
        var usage: TokenUsage
        var reason: FinishReason
    }

    private func streamTurn(request: LLMRequest, model: String) async throws -> Turn {
        guard let client else { throw LLMError.emptyResponse }

        // Non-streaming fallback path (some self-hosted endpoints).
        if !request.stream {
            let (message, usage) = try await client.complete(request)
            streamingText = message.text
            return Turn(message: message, usage: usage, reason: message.toolCalls.isEmpty ? .stop : .toolUse)
        }

        var text = ""
        var calls: [ToolCall] = []
        var callNames: [String: String] = [:]
        var callArgs: [String: String] = [:]
        var callOrder: [String] = []
        var usage = TokenUsage()
        var reason: FinishReason = .unknown

        do {
            for try await event in client.stream(request) {
                try Task.checkCancellation()
                switch event {
                case .textDelta(let delta):
                    text += delta
                    streamingText = text
                    // Fence the very first token so the UI can show the cursor.
                    if text.count <= delta.count { Haptics.selection() }

                case .thinkingDelta(let delta):
                    thinkingText += delta

                case .toolCallStarted(let id, let name):
                    if !callOrder.contains(id) { callOrder.append(id) }
                    callNames[id] = name
                    if callArgs[id] == nil { callArgs[id] = "" }
                    activity.append(ToolActivity(
                        id: id, toolName: name,
                        summary: "Preparing call…", detail: "",
                        phase: .running, startedAt: Date()
                    ))

                case .toolCallArgumentsDelta(let id, let fragment):
                    callArgs[id, default: ""] += fragment
                    if let index = activity.firstIndex(where: { $0.id == id }) {
                        activity[index].detail = callArgs[id] ?? ""
                    }

                case .usage(let newUsage):
                    usage = newUsage

                case .completed(let finishReason, let finalUsage):
                    reason = finishReason
                    usage = finalUsage.total > 0 ? finalUsage : usage
                }
            }
        } catch let error as LLMError {
            // Model rejected → retry once with a fallback id before surfacing.
            if error.suggestsModelFallback,
               let fallback = await router.fallback(for: model, provider: request.model.isEmpty ? settings.provider : settings.provider),
               fallback != model {
                warnings.append("Model \(model) unavailable — switched to \(fallback).")
                var retry = request
                retry.model = fallback
                return try await streamTurn(request: retry, model: fallback)
            }
            throw error
        }

        for id in callOrder {
            let name = callNames[id] ?? "unknown"
            calls.append(ToolCall(id: id, name: name, argumentsJSON: callArgs[id]?.isEmpty == false ? callArgs[id]! : "{}"))
        }

        var blocks: [MessageBlock] = []
        if !text.isEmpty { blocks.append(.text(text)) }

        return Turn(
            message: ChatMessage(role: .assistant, blocks: blocks, toolCalls: calls),
            usage: usage,
            reason: calls.isEmpty ? reason : .toolUse
        )
    }

    // MARK: - Tool execution

    private func executeTools(_ calls: [ToolCall], conversationID: String) async -> [ChatMessage] {
        guard let registry else { return [] }
        var results: [ChatMessage] = []

        // Partition: concurrency-safe tools run together; everything else runs
        // serially, because a browser session or a git push is stateful.
        var parallelBatch: [(ToolCall, AgentTool)] = []
        var serialQueue: [(ToolCall, AgentTool)] = []

        for call in calls {
            guard let tool = await registry.tool(named: call.name) else {
                results.append(ChatMessage(
                    role: .tool,
                    blocks: [.text("ERROR: unknown tool “\(call.name)”. Available: \(await registry.allNames().joined(separator: ", "))")],
                    toolCallID: call.id,
                    toolName: call.name,
                    isToolError: true
                ))
                continue
            }
            if tool.isConcurrencySafe { parallelBatch.append((call, tool)) }
            else { serialQueue.append((call, tool)) }
        }

        // ── Parallel phase ──────────────────────────────────────────────────
        if parallelBatch.count > 1 {
            appendTerminal("Running \(parallelBatch.count) tools in parallel…", stream: .system)
        }
        let parallelResults = await withTaskGroup(of: (String, String, Bool, ToolResult).self) { group in
            for (call, tool) in parallelBatch {
                group.addTask { [weak self] in
                    guard let self else {
                        return (call.id, call.name, false, ToolResult.failure("Engine released"))
                    }
                    let outcome = await self.prepare(call: call, tool: tool, conversationID: conversationID)
                    switch outcome {
                    case .denied(let reason):
                        return (call.id, call.name, true, ToolResult.failure(
                            "DENIED BY USER: \(reason ?? "no reason given"). Do not retry this action; propose an alternative.",
                            hint: "Respect the denial and continue with a different approach."
                        ))
                    case .execute:
                        let result = await self.perform(call: call, tool: tool, conversationID: conversationID)
                        return (call.id, call.name, result.isError, result)
                    }
                }
            }
            var collected: [(String, String, Bool, ToolResult)] = []
            for await item in group { collected.append(item) }
            return collected
        }

        for (id, name, isError, result) in parallelResults {
            finaliseActivity(id: id, result: result)
            results.append(makeToolMessage(callID: id, name: name, result: result, isError: isError))
        }

        // ── Serial phase ────────────────────────────────────────────────────
        for (call, tool) in serialQueue {
            try? Task.checkCancellation()
            let outcome = await prepare(call: call, tool: tool, conversationID: conversationID)
            switch outcome {
            case .denied(let reason):
                let result = ToolResult.failure(
                    "DENIED BY USER: \(reason ?? "no reason given"). Do not retry; propose an alternative.",
                    hint: "Continue the task with a different approach."
                )
                finaliseActivity(id: call.id, result: result)
                results.append(makeToolMessage(callID: call.id, name: call.name, result: result, isError: true))

            case .execute:
                let result = await perform(call: call, tool: tool, conversationID: conversationID)
                finaliseActivity(id: call.id, result: result)
                results.append(makeToolMessage(callID: call.id, name: call.name, result: result, isError: result.isError))
            }
        }

        return results
    }

    private enum PrepareOutcome {
        case execute
        case denied(String?)
    }

    /// Runs the human-in-the-loop gate for one call.
    private func prepare(call: ToolCall, tool: AgentTool, conversationID: String) async -> PrepareOutcome {
        guard let request = tool.approvalRequest(for: call) else { return .execute }

        if settings.autoApproveSafeTools && request.risk <= .write {
            return .execute
        }

        if let index = activity.firstIndex(where: { $0.id == call.id }) {
            activity[index].phase = .awaiting
            activity[index].summary = request.summary
        }
        state = .awaitingApproval(request.id)
        pendingApproval = request
        Haptics.warning()

        let decision = await gate.wait(for: request)

        pendingApproval = nil
        switch decision {
        case .approved:
            appendTerminal("Approved: \(tool.name)", stream: .system)
            return .execute
        case .denied(let reason):
            appendTerminal("Denied: \(tool.name)", stream: .stderr)
            if let index = activity.firstIndex(where: { $0.id == call.id }) {
                activity[index].phase = .denied
                activity[index].summary = "Denied by user"
            }
            return .denied(reason)
        }
    }

    /// Executes one tool and mirrors its live output into the workspace.
    private func perform(call: ToolCall, tool: AgentTool, conversationID: String) async -> ToolResult {
        if let index = activity.firstIndex(where: { $0.id == call.id }) {
            activity[index].phase = .running
            activity[index].detail = call.argumentsJSON
        }

        let context = ToolContext(
            toolCallID: call.id,
            conversationID: conversationID,
            emit: { [weak self] update in
                Task { @MainActor in self?.apply(update) }
            },
            progress: { [weak self] text in
                Task { @MainActor in
                    guard let self, let index = self.activity.firstIndex(where: { $0.id == call.id }) else { return }
                    self.activity[index].summary = text
                }
            }
        )

        let result = await tool.execute(call: call, context: context)
        return result
    }

    private func makeToolMessage(callID: String, name: String, result: ToolResult, isError: Bool) -> ChatMessage {
        ChatMessage(
            role: .tool,
            blocks: [.text(result.content)],
            toolCallID: callID,
            toolName: name,
            isToolError: isError
        )
    }

    private func finaliseActivity(id: String, result: ToolResult) {
        guard let index = activity.firstIndex(where: { $0.id == id }) else { return }
        activity[index].phase = result.isError ? .failure : .success
        activity[index].summary = result.displaySummary
        activity[index].finishedAt = Date()
        advancePlan(forTool: activity[index].toolName, succeeded: !result.isError)
    }

    /// Moves the plan rail forward: the step matching the tool that just ran is
    /// marked done, and the next pending step becomes active.
    private func advancePlan(forTool toolName: String, succeeded: Bool) {
        guard var currentPlan = plan else { return }

        if let index = currentPlan.steps.firstIndex(where: {
            $0.status != .done && $0.status != .failed && $0.expectedTool == toolName
        }) {
            currentPlan.steps[index].status = succeeded ? .done : .failed
            currentPlan.steps[index].finishedAt = Date()
        } else if let active = currentPlan.steps.firstIndex(where: { $0.status == .active }) {
            if succeeded {
                currentPlan.steps[active].status = .done
                currentPlan.steps[active].finishedAt = Date()
            }
        }

        if let next = currentPlan.steps.firstIndex(where: { $0.status == .pending }) {
            currentPlan.steps[next].status = .active
            currentPlan.steps[next].startedAt = Date()
        }

        plan = currentPlan
    }

    private func apply(_ update: LiveUpdate) {
        switch update.kind {
        case .terminal(let text, let stream):
            appendTerminal(text, stream: stream)
        case .browserScreenshot(let data, let url, let action):
            browserFrames.append(BrowserFrame(image: data, url: url, action: action))
            if browserFrames.count > 30 { browserFrames.removeFirst(browserFrames.count - 30) }
        case .browserState(let url, let title):
            appendTerminal("Browser → \(title) · \(url)", stream: .system)
        case .toolActivity(let tool, let detail):
            appendTerminal("[\(tool)] \(detail)", stream: .stdout)
        }
    }

    private func appendTerminal(_ text: String, stream: TerminalStream) {
        terminalLines.append(TerminalLine(text: text, stream: stream))
        if terminalLines.count > 800 { terminalLines.removeFirst(terminalLines.count - 800) }
    }

    // MARK: - Recovery

    private func handleLLMFailure(_ error: LLMError, conversationID: String) async {
        state = .failed(error.localizedDescription)
        warnings.append(error.localizedDescription)
        appendTerminal("LLM failure: \(error.localizedDescription)", stream: .stderr)
        Haptics.error()

        if case .contextOverflow = error {
            await compressHistory(aggressive: true)
            warnings.append("Context was compacted. Send “continue” to resume.")
        }
    }

    /// Map-reduce compression: old turns → one summary block. Keeps the last
    /// four messages verbatim so the immediate task state survives.
    private func compressHistory(aggressive: Bool = false) async {
        guard history.count > 6, self.client != nil else { return }
        let keep = aggressive ? 2 : 4
        let head = Array(history.prefix(max(0, history.count - keep - 1)))
        let tail = Array(history.suffix(keep))
        guard !head.isEmpty else { return }

        let transcript = head.map { message -> String in
            "[\(message.role.rawValue)] " + message.blocks.map(\.approximateText).joined(separator: " ")
        }.joined(separator: "\n")

        let route = await router.route(.summarization)
        let request = LLMRequest(
            model: route.model,
            system: "Summarise this agent transcript into a dense state briefing. Preserve: the user's goal, decisions made, exact identifiers/URLs/paths, tool outputs that still matter, and what remains to do. Max 400 words. No preamble.",
            messages: [.user(transcript)],
            temperature: 0.1,
            maxTokens: 900,
            stream: false
        )

        do {
            let summarizer = try await LLMClientFactory.make(provider: route.provider, secrets: secrets)
            let (message, usage) = try await summarizer.complete(request)
            lastUsage = lastUsage + usage
            cumulativeUSD += ModelPricing.forModel(route.model).cost(usage: usage)
            history = [ChatMessage.system("Compressed context from earlier in this session:\n\(message.text)")] + tail
            appendTerminal("Context compacted: \(head.count) turns → 1 briefing.", stream: .system)
        } catch {
            // Hard fallback: drop oldest turns. Never let compression block the run.
            history = Array(history.suffix(6))
            appendTerminal("Context trimmed (summariser unavailable).", stream: .system)
        }
    }

    // MARK: - Persistence

    private func commitConversation(conversationID: String,
                                    prompt: String,
                                    answer: String,
                                    attachments: [ConversationAttachment],
                                    artifacts: [FileFactory.GeneratedArtifact] = []) {
        let container = Persistence.container
        let context = ModelContext(container)

        let descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.id == conversationID }
        )
        guard let conversation = try? context.fetch(descriptor).first else { return }

        if conversation.title == "New session" || conversation.title.isEmpty {
            conversation.title = String(prompt.prefix(64))
        }
        conversation.updatedAt = Date()
        conversation.providerRaw = settings.provider.rawValue
        conversation.modelID = lastModel

        // Persist only turns not already stored (the engine owns ordering).
        let existing = Set(conversation.messages.map(\.id))
        var sequence = (conversation.messages.map(\.sequence).max() ?? -1) + 1

        // Attachments are rendered from the vault; store a pointer note only.
        if !existing.contains("prompt-\(conversationID)-\(sequence)") {
            let userMessage = StoredMessage(
                id: "prompt-\(conversationID)-\(sequence)",
                role: .user,
                text: prompt,
                sequence: sequence
            )
            userMessage.conversation = conversation
            context.insert(userMessage)
            sequence += 1
        }

        let assistant = StoredMessage(role: .assistant, text: answer, sequence: sequence)
        assistant.conversation = conversation
        assistant.status = .complete
        context.insert(assistant)

        // Spend ledger for the budget meter.
        for record in recentSpendRecords() {
            context.insert(record)
        }

        try? context.save()

        // Mirror artifacts into the vault index.
        for artifact in artifacts where artifact.createdAt > Date().addingTimeInterval(-600) {
            // #Predicate can only capture simple values, not a struct member
            // expression, so hoist the name into a local first.
            let artifactName = artifact.fileName
            let exists = (try? context.fetch(FetchDescriptor<ArtifactRecord>(
                predicate: #Predicate<ArtifactRecord> { $0.fileName == artifactName }
            )).isEmpty == false) ?? false
            guard !exists else { continue }
            let record = ArtifactRecord(
                fileName: artifact.fileName,
                mimeType: artifact.mimeType,
                byteCount: artifact.byteCount,
                relativePath: artifact.relativePath,
                kind: ArtifactKind.infer(from: artifact.fileName, mimeType: artifact.mimeType),
                previewText: artifact.preview
            )
            record.conversation = conversation
            context.insert(record)
        }
        try? context.save()
    }

    private var pendingSpend: [SpendRecord] = []

    func noteSpend(model: String, provider: LLMProvider, usage: TokenUsage, phase: AgentModelRole) {
        let usd = ModelPricing.forModel(model).cost(usage: usage)
        cumulativeUSD += usd
        pendingSpend.append(SpendRecord(model: model, provider: provider, usage: usage, usd: usd, phase: phase))
    }

    private func recentSpendRecords() -> [SpendRecord] {
        defer { pendingSpend.removeAll() }
        return pendingSpend
    }

    private func distillMemory(prompt: String, answer: String, conversationID: String) {
        guard settings.memoryEnabled, let memory else { return }
        memory.distill(userText: prompt, assistantText: answer, conversationID: conversationID)
    }

    // MARK: - Helpers

    /// Mirrors the live run into the app group so the Live Activity and the
    /// status widget can render it. Called at start, on every phase change and
    /// at the terminal step.
    private func publishSnapshot() {
        Task { [weak self] in
            guard let self else { return }
            recentArtifactCount = await files.recentArtifacts.count
        }
        let activeTool = activity.last(where: { $0.phase == .running })?.toolName ?? ""
        let planCount = plan?.steps.count ?? 0
        let doneCount = plan?.steps.filter { $0.status == .done }.count ?? 0

        RunSnapshot.publish(
            phase: state.phase,
            iteration: currentIteration,
            maxIterations: max(1, settings.maxIterations),
            currentTool: activeTool,
            progress: planCount > 0 ? Double(doneCount) / Double(planCount) : 0,
            headline: activeTool.isEmpty ? (plan?.title ?? "") : "\(activeTool) · \(doneCount)/\(planCount)",
            isActive: state.isActive,
            artifacts: recentArtifactCount
        )
    }

    private func reset() {
        state = .idle
        plan = nil
        streamingText = ""
        thinkingText = ""
        activity = []
        pendingApproval = nil
        warnings = []
        terminalLines = []
        browserFrames = []
        cumulativeUSD = 0
        currentIteration = 0
    }

    private func workspaceSummary(attachments: [ConversationAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        return AttachmentFormatter.planningSummary(for: attachments)
    }

    private func estimatedInputTokens(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { partial, message in
            partial + message.blocks.reduce(0) { inner, block in
                switch block {
                case .text(let text): return inner + TokenEstimator.text(text)
                case .image: return inner + 1_100
                case .inlineFile(let data, _, _): return inner + TokenEstimator.bytes(Int64(data.count))
                case .providerFile: return inner + 2_000
                }
            }
        }
    }

    /// Keep the window bounded: system note + everything, but drop images from
    /// ancient turns (they are the expensive part and rarely needed twice).
    private func compacted(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.count > 8 else { return messages }
        let cutoff = messages.count - 6
        return messages.enumerated().map { index, message in
            guard index < cutoff, message.role == .user else { return message }
            var copy = message
            copy.blocks = message.blocks.filter {
                if case .image = $0 { return false }
                return true
            }
            return copy
        }
    }
}

// MARK: - Plan decoding

enum PlanDecoder {

    struct Wire: Decodable {
        struct Step: Decodable {
            var summary: String
            var tool: String?
        }
        var title: String
        var risk: String?
        var estimated_iterations: Int?
        var steps: [Step]
    }

    static func decode(_ text: String) -> AgentPlan? {
        guard let json = extractJSONObject(from: text) else { return nil }
        guard let data = json.data(using: .utf8),
              let wire = try? JSONDecoder().decode(Wire.self, from: data),
              !wire.steps.isEmpty else { return nil }

        let steps = wire.steps.prefix(9).enumerated().map { index, step in
            PlanStep(order: index, summary: step.summary, expectedTool: step.tool)
        }

        let risk = RiskLevel(rawValue: wire.risk ?? "safe") ?? .safe

        return AgentPlan(
            title: wire.title,
            steps: Array(steps),
            estimatedIterations: wire.estimated_iterations ?? max(3, steps.count + 1),
            riskLevel: risk
        )
    }

    /// Pulls the first balanced JSON object out of prose/markdown fences.
    static func extractJSONObject(from text: String) -> String? {
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false

        for index in text.indices {
            let char = text[index]
            if inString {
                if escaped { escaped = false }
                else if char == "\\" { escaped = true }
                else if char == "\"" { inString = false }
                continue
            }
            if char == "\"" { inString = true; continue }
            if char == "{" {
                if depth == 0 { start = index }
                depth += 1
            } else if char == "}" {
                depth -= 1
                if depth == 0, let start {
                    return String(text[start...index])
                }
            }
        }
        return nil
    }
}
