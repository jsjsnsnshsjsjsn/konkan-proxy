//
//  ChatView.swift
//  ApexAgent
//
//  The primary surface. Structure:
//    • Header with live run state + spend meter
//    • Scrollable transcript (user bubbles, agent turns, tool activity, artifacts)
//    • Collapsible plan rail while a run is active
//    • Composer with attachments, voice, cost pre-flight and send
//  iPad gets the same view constrained to a readable column.
//

import SwiftUI
import SwiftData
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {

    let conversationID: String

    @Environment(AppContainer.self) private var container
    @Environment(AppSettings.self) private var settings
    @Environment(AgentEngine.self) private var engine
    @Environment(SpeechTranscriber.self) private var transcriber
    @Environment(\.modelContext) private var modelContext

    @Query private var conversations: [Conversation]

    @State private var draft = ""
    @State private var attachments: [ConversationAttachment] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showEstimateSheet = false
    @State private var pendingEstimate: BatchEstimate?
    @State private var showApprovalSheet = false
    @State private var lastAssistantText = ""
    @State private var scrollTarget: String?

    private var conversation: Conversation? {
        conversations.first { $0.id == conversationID }
    }

    private var messages: [StoredMessage] {
        conversation?.sortedMessages ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if messages.isEmpty && !engine.state.isActive {
                            EmptyStateView(onSuggestion: { suggestion in
                                draft = suggestion
                            })
                            .padding(.top, 40)
                        }

                        ForEach(messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }

                        if engine.state.isActive || !engine.streamingText.isEmpty {
                            liveTurn
                                .id("live")
                        }
                    }
                    .padding(.horizontal, Theme.Metrics.screenPadding)
                    .padding(.vertical, 14)
                    .frame(maxWidth: Theme.Metrics.readableMaxWidth)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: engine.streamingText) { _, _ in
                    withAnimation(Theme.Motion.gentle) { proxy.scrollTo("live", anchor: .bottom) }
                }
                .onChange(of: messages.count) { _, _ in
                    if let last = messages.last {
                        withAnimation(Theme.Motion.gentle) { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }

            composer
        }
        .background(Theme.Palette.void)
        .navigationTitle(conversation?.title ?? "ApexAgent")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: engine.pendingApproval) { _, request in
            showApprovalSheet = request != nil
            if let request {
                NotificationScheduler.notifyApprovalNeeded(tool: request.toolName, summary: request.summary)
            }
        }
        .sheet(isPresented: $showApprovalSheet, onDismiss: {
            // Dismissal without a decision is a denial.
            if let pending = engine.pendingApproval {
                engine.resolveApproval(id: pending.id, approved: false, reason: "Sheet dismissed")
            }
        }) {
            if let request = engine.pendingApproval {
                ApprovalModalView(request: request) { approved, reason in
                    engine.resolveApproval(id: request.id, approved: approved, reason: reason)
                    showApprovalSheet = false
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.Palette.surfaceRaised)
            }
        }
        .sheet(isPresented: $showEstimateSheet) {
            if let estimate = pendingEstimate {
                CostEstimateSheet(estimate: estimate,
                                  imageCount: attachments.imageCount,
                                  videoCount: attachments.videoCount,
                                  fileCount: attachments.fileCount,
                                  model: settings.model(for: .multimodal)) {
                    showEstimateSheet = false
                    Task { await send() }
                } onCancel: {
                    showEstimateSheet = false
                }
                .presentationDetents([.medium, .large])
                .presentationBackground(Theme.Palette.surfaceRaised)
            }
        }
        .photosPicker(isPresented: $showPhotoPicker,
                      selection: $photoItems,
                      maxSelectionCount: max(1, SharedConstants.maxImages - attachments.imageCount),
                      matching: .any(of: [.images, .videos]))
        .modifier(DocumentPickerModifier(isPresented: $showFilePicker) { urls in
            handleFileImport(urls)
        })
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await ingestPhotos(items) }
        }
        .onChange(of: conversationID) { _, _ in
            attachments = []
            draft = ""
            Task { await AttachmentCache.shared.clear() }
        }
        .onAppear {
            Task { await AttachmentCache.shared.replace(with: attachments) }
            wireSharedImporter()
            mergePendingShareImports()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(stateColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: stateColor.opacity(0.8), radius: 4)
                    .opacity(engine.state.isActive ? 1 : 0.6)
                Text(stateLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textSecondary)
            }

            if settings.routerEnabled {
                StatusChip(text: settings.model(for: .execution), systemImage: "cpu", tone: .violet)
            }

            Spacer()

            if container.estimator.monthToDate > 0 {
                StatusChip(text: String(format: "$%.3f / mo", container.estimator.monthToDate),
                           systemImage: "creditcard", tone: container.estimator.monthToDate > settings.monthlyBudgetUSD ? .coral : .neutral)
            }

            if engine.state.isActive {
                Button {
                    engine.cancel()
                    Haptics.warning()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.Palette.coral)
                        .padding(7)
                        .background(Theme.Palette.coral.opacity(0.14), in: Circle())
                }
            }
        }
        .padding(.horizontal, Theme.Metrics.screenPadding)
        .padding(.vertical, 9)
        .background(Theme.Palette.surface.opacity(0.85))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.Palette.hairline).frame(height: 1)
        }
    }

    private var stateColor: Color {
        switch engine.state {
        case .idle, .finished: return Theme.Palette.success
        case .planning: return Theme.Palette.violet
        case .running: return Theme.Palette.teal
        case .awaitingApproval: return Theme.Palette.amber
        case .failed: return Theme.Palette.coral
        case .cancelled: return Theme.Palette.textTertiary
        }
    }

    private var stateLabel: String {
        switch engine.state {
        case .idle: return L10n.stateReady
        case .planning: return L10n.statePlanning
        case .running(let iteration): return "\(L10n.stateRunning) · \(iteration)"
        case .awaitingApproval: return L10n.stateApproval
        case .finished: return L10n.stateDone
        case .failed: return L10n.stateFailed
        case .cancelled: return L10n.stop
        }
    }

    // MARK: - Message rows

    @ViewBuilder
    private func messageRow(_ message: StoredMessage) -> some View {
        switch message.role {
        case .user:
            userBubble(message.text)
        case .assistant:
            agentBubble(message)
        case .tool, .system:
            EmptyView()
        }
    }

    private func userBubble(_ text: String) -> some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 6) {
                Text(BidiText.isolate(text))
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineSpacing(3)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Theme.Palette.brass.opacity(0.13))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Theme.Palette.brass.opacity(0.22), lineWidth: 1)
                    )
            }
        }
    }

    private func agentBubble(_ message: StoredMessage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.Palette.brassSoft)
                Text("ApexAgent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.brassSoft)
                if message.status == .failed {
                    StatusChip(text: L10n.stateFailed, tone: .coral)
                }
            }
            MarkdownRenderer(markdown: message.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Live turn

    private var liveTurn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.Palette.brassSoft)
                Text("ApexAgent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.brassSoft)
                StatusChip(text: stateLabel, tone: engine.state.isAwaitingApproval ? .amber : .teal)
            }

            if let plan = engine.plan {
                PlanRail(plan: plan, progress: engine.plan?.progress ?? 0)
            }

            ForEach(engine.activity.suffix(6)) { activity in
                ToolActivityRow(activity: activity)
            }

            if !engine.thinkingText.isEmpty {
                ThinkingDisclosure(text: engine.thinkingText)
            }

            if !engine.streamingText.isEmpty {
                MarkdownRenderer(markdown: engine.streamingText, isStreaming: engine.state.isActive)
            }

            ForEach(engine.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.amber)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: Theme.Metrics.cardRadius, style: .continuous)
                .fill(Theme.Palette.surface.opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(Theme.Palette.hairline, lineWidth: 1)
        )
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 10) {
            if !attachments.isEmpty {
                attachmentStrip
            }

            if transcriber.isRecording {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .foregroundStyle(Theme.Palette.coral)
                        .symbolEffect(.variableColor.iterative)
                    Text(transcriber.liveTranscript.isEmpty ? "Listening…" : transcriber.liveTranscript)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 4)
            }

            HStack(alignment: .bottom, spacing: 10) {
                Menu {
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label("\(L10n.images) · \(L10n.videos)", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        showFilePicker = true
                    } label: {
                        Label(L10n.files, systemImage: "doc.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.06), in: Circle())
                }

                HStack(alignment: .bottom, spacing: 8) {
                    TextField(L10n.composerPlaceholder, text: $draft, axis: .vertical)
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1...6)
                        .environment(\.layoutDirection,
                                      BidiText.composerDirection(draft: draft, preferred: settings.layoutDirection))

                    if settings.speechEnabled {
                        Button {
                            Task { await toggleDictation() }
                        } label: {
                            Image(systemName: transcriber.isRecording ? "mic.fill" : "mic")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(transcriber.isRecording ? Theme.Palette.coral : Theme.Palette.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Theme.Palette.surfaceRaised)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1)
                )

                Button {
                    Task { await prepareSend() }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black.opacity(canSend ? 0.9 : 0.35))
                        .frame(width: 38, height: 38)
                        .background(
                            Circle().fill(canSend ? Theme.Gradients.brass
                                                  : LinearGradient(colors: [Color.white.opacity(0.12)], startPoint: .top, endPoint: .bottom))
                        )
                }
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, Theme.Metrics.screenPadding)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Theme.Palette.surface.opacity(0.6))
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.Palette.hairline).frame(height: 1)
        }
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !engine.state.isActive
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                ForEach(attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let thumb = attachment.thumbnail, let image = UIImage(data: thumb) {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                VStack(spacing: 4) {
                                    Image(systemName: attachment.symbol)
                                        .font(.system(size: 18))
                                        .foregroundStyle(Theme.Palette.brassSoft)
                                    Text(attachment.formattedSize)
                                        .font(.system(size: 8))
                                        .foregroundStyle(Theme.Palette.textTertiary)
                                }
                            }
                        }
                        .frame(width: 62, height: 62)
                        .background(Theme.Palette.surfaceRaised)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Button {
                            attachments.removeAll { $0.id == attachment.id }
                            Task { await AttachmentCache.shared.remove(attachment.id) }
                            Haptics.selection()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.white, Color.black.opacity(0.75))
                        }
                        .offset(x: 4, y: -4)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Sending

    private func prepareSend() async {
        guard canSend else { return }

        // Pre-flight cost confirmation for heavy batches.
        if settings.confirmBeforeExpensiveRuns, attachments.count >= 8 {
            let averageDuration = attachments.compactMap(\.durationSeconds).reduce(0, +)
                / Double(max(1, attachments.videoCount))
            pendingEstimate = CostEstimator.estimate(
                images: attachments.imageCount,
                videos: attachments.videoCount,
                averageVideoSeconds: averageDuration > 0 ? averageDuration : 25,
                files: attachments.fileCount,
                averageFilePages: 12,
                model: settings.model(for: .multimodal)
            )
            showEstimateSheet = true
            return
        }
        await send()
    }

    private func send() async {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        let sentAttachments = attachments
        draft = ""
        attachments = []
        photoItems = []

        Haptics.impact(.medium)

        // Persist the user message immediately so the transcript reflows now.
        guard let conversation = ensureConversation() else {
            Haptics.error()
            return
        }
        let sequence = (conversation.messages.map(\.sequence).max() ?? -1) + 1
        let userMessage = StoredMessage(role: .user, text: prompt, sequence: sequence)
        userMessage.conversation = conversation
        modelContext.insert(userMessage)
        conversation.updatedAt = Date()
        if conversation.title == "New session" || conversation.title.isEmpty {
            conversation.title = String(prompt.prefix(60))
        }
        try? modelContext.save()

        await AttachmentCache.shared.replace(with: sentAttachments)

        engine.start(
            prompt: prompt,
            attachments: sentAttachments,
            history: historyFromStore().dropLast().map { $0 },
            conversationID: conversation.id
        )

        // When the run completes, persist the assistant turn.
        Task { await persistOnCompletion() }
    }

    private func persistOnCompletion() async {
        // Lightweight polling keeps this decoupled from engine internals.
        while engine.state.isActive {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard let conversation = ensureConversation() else { return }
        let text = engine.streamingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let sequence = (conversation.messages.map(\.sequence).max() ?? -1) + 1
        let message = StoredMessage(role: .assistant, text: text, sequence: sequence)
        message.thinking = engine.thinkingText
        message.status = {
            if case .failed = engine.state { return .failed }
            return .complete
        }()
        message.conversation = conversation
        modelContext.insert(message)
        try? modelContext.save()

        if settings.speechEnabled {
            transcriber.speak(text, language: settings.appLanguage.localeIdentifier)
        }
        if case .finished = engine.state {
            NotificationScheduler.notifyCompletion(title: "ApexAgent finished", body: text)
        }
    }

    private func historyFromStore() -> [ChatMessage] {
        guard let conversation else { return [] }
        return conversation.sortedMessages.compactMap { stored in
            switch stored.role {
            case .user: return ChatMessage.user(stored.text)
            case .assistant: return ChatMessage.assistant(stored.text)
            default: return nil
            }
        }
    }

    @discardableResult
    private func ensureConversation() -> Conversation? {
        if let existing = conversation { return existing }
        let new = Conversation(id: conversationID,
                               languageCode: settings.appLanguage.rawValue,
                               providerRaw: settings.provider.rawValue,
                               modelID: settings.model(for: .execution))
        modelContext.insert(new)
        try? modelContext.save()
        return new
    }

    // MARK: - Attachment ingestion

    private func ingestPhotos(_ items: [PhotosPickerItem]) async {
        let importer = MediaImporter()
        for item in items {
            guard attachments.imageCount + attachments.videoCount <
                    SharedConstants.maxImages + SharedConstants.maxVideos else { break }
            if let attachment = await importer.importPhotoItem(item) {
                await MainActor.run {
                    attachments = (attachments + [attachment]).respectingLimits()
                }
                await AttachmentCache.shared.append([attachment])
            }
        }
        await MainActor.run {
            photoItems = []
            Haptics.success()
        }
    }

    private func handleFileImport(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            let importer = MediaImporter()
            for url in urls {
                if let attachment = await importer.importFile(at: url) {
                    await MainActor.run {
                        attachments = (attachments + [attachment]).respectingLimits()
                    }
                    await AttachmentCache.shared.append([attachment])
                }
            }
            await MainActor.run { Haptics.success() }
        }
    }

    /// Share-extension imports land in `AppContainer.importer`; route them into
    /// the composer as soon as the chat appears.
    private func wireSharedImporter() {
        container.importer.onImport = { [self] imported in
            Task { @MainActor in
                attachments = (attachments + imported).respectingLimits()
                await AttachmentCache.shared.append(imported)
                Haptics.success()
            }
        }
    }

    private func mergePendingShareImports() {
        let pending = container.importer.lastImported
        guard !pending.isEmpty else { return }
        attachments = (attachments + pending).respectingLimits()
        Task { await AttachmentCache.shared.append(pending) }
    }

    private func toggleDictation() async {
        if transcriber.isRecording {
            transcriber.stopDictation()
            if !transcriber.liveTranscript.isEmpty {
                draft += (draft.isEmpty ? "" : " ") + transcriber.liveTranscript
            }
        } else {
            await transcriber.startDictation { partial in
                // Live preview into the composer without clobbering typed text.
                if draft.isEmpty { draft = partial }
            }
        }
    }
}
