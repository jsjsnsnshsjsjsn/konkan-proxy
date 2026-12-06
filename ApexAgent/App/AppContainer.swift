//
//  AppContainer.swift
//  ApexAgent
//
//  Composition root. Everything is constructed once and shared through the
//  SwiftUI environment, which keeps views free of dependencies and makes the
//  graph testable.
//

import Foundation
import SwiftData
import SwiftUI
import Observation

// MARK: - Persistence

enum Persistence {

    static let schema = Schema([
        Conversation.self,
        StoredMessage.self,
        MemoryRecord.self,
        ArtifactRecord.self,
        SpendRecord.self
    ])

    /// Shared container. Falls back to an in-memory store if the on-disk store
    /// cannot be opened (e.g. a schema change during development) so the app
    /// degrades gracefully instead of crashing on launch.
    static let container: ModelContainer = {
        // `groupContainer:` is NOT safe to request unconditionally.
        //
        // It asks SwiftData to open the store inside an App Group container,
        // which requires the App Groups entitlement. When the app is re-signed
        // with a free Apple ID it does not get that entitlement — and SwiftData
        // does not degrade gracefully: ModelContainer throws, the store never
        // opens, and the app dies on launch. The user sees an icon that bounces
        // and closes, which is indistinguishable from "the build is broken".
        //
        // So: use the shared container only when the entitlement is actually in
        // effect, and fall back to the app's own Application Support directory
        // otherwise. Persistence.reminder explains the reduced capability once.
        let inSharedGroup = SharedConstants.hasAppGroup

        let configuration = ModelConfiguration(
            "ApexAgent",
            schema: schema,
            isStoredInMemoryOnly: false,
            allowsSave: true,
            // `.none` means "the app's own container", which needs no
            // entitlement. (The parameter is not Optional, so `nil` will not
            // compile — a real error that cost a build.)
            groupContainer: inSharedGroup
                ? .identifier(SharedConstants.appGroupID)
                : ModelConfiguration.GroupContainer.none,
            cloudKitDatabase: .none
        )
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            // Second attempt without the group container: even when the
            // entitlement exists, a stale store written by a differently
            // signed build can fail to open.
            if inSharedGroup {
                let privateConfig = ModelConfiguration(
                    "ApexAgent",
                    schema: schema,
                    isStoredInMemoryOnly: false,
                    allowsSave: true,
                    cloudKitDatabase: .none
                )
                if let container = try? ModelContainer(for: schema, configurations: [privateConfig]) {
                    return container
                }
            }
            // Last resort: in-memory. The app is fully usable, data just does
            // not survive a relaunch — far better than a black screen.
            assertionFailure("Persistent store failed to open: \(error)")
            let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            return try! ModelContainer(for: schema, configurations: [memory])
        }
    }()

    /// Convenience for tools that need their own context.
    @MainActor
    static func memoryStore() -> MemoryStore {
        MemoryStore(context: ModelContext(container))
    }
}

// MARK: - Container

@MainActor
@Observable
final class AppContainer {

    static let shared: AppContainer = AppContainer()

    // Services
    let settings: AppSettings
    let secrets: KeychainManager
    let transcriber: SpeechTranscriber
    let selfHosted: SelfHostedClient
    let media: BatchMediaProcessor
    let files: FileFactory
    let github: GitHubIPAService
    let browser: BrowserAutomationService
    let engine: AgentEngine
    let importer: SharedBatchImporter
    let estimator: SpendLedger

    var modelContainer: ModelContainer { Persistence.container }

    /// The conversation currently open. Owned here so the Share Extension
    /// import and the deep link both know where to drop attachments.
    var activeConversationID: String?

    private init() {
        let settings = AppSettings.shared
        let secrets = KeychainManager.shared
        let transcriber = SpeechTranscriber()
        let selfHosted = SelfHostedClient(secrets: secrets)
        let media = BatchMediaProcessor(settings: settings, secrets: secrets,
                                        selfHosted: selfHosted, transcriber: transcriber)
        let files = FileFactory(settings: settings, selfHosted: selfHosted)
        let github = GitHubIPAService(secrets: secrets)
        let browser = BrowserAutomationService(secrets: secrets, settings: settings, selfHosted: selfHosted)
        let estimator = SpendLedger(container: Persistence.container)

        self.settings = settings
        self.secrets = secrets
        self.transcriber = transcriber
        self.selfHosted = selfHosted
        self.media = media
        self.files = files
        self.github = github
        self.browser = browser
        self.estimator = estimator
        self.importer = SharedBatchImporter(settings: settings)

        let engine = AgentEngine(
            settings: settings,
            secrets: secrets,
            memory: nil,
            media: media,
            files: files,
            github: github,
            browser: browser
        )
        engine.onSpend = { model, provider, usage, role, conversationID in
            estimator.record(model: model, provider: provider, usage: usage,
                             phase: role, conversationID: conversationID)
        }
        self.engine = engine
    }

    /// Wires the memory store once the model context exists (called by RootView).
    func attachMemory() {
        guard engine.memoryStore == nil else { return }
        engine.attachMemory(Persistence.memoryStore())
    }

    /// Handles `apexagent://import?id=…`.
    func handleDeepLink(_ url: URL) {
        guard url.scheme == SharedConstants.urlScheme else { return }
        Task {
            await importer.importPending()
        }
    }
}

// MARK: - Spend ledger

/// Reads and writes the API spend ledger so the Settings screen can show
/// today / month-to-date against the user's budget.
@MainActor
@Observable
final class SpendLedger {

    private let context: ModelContext

    private(set) var today: Double = 0
    private(set) var monthToDate: Double = 0
    private(set) var allTime: Double = 0
    private(set) var recentTurns: [SpendRecord] = []

    init(container: ModelContainer) {
        self.context = ModelContext(container)
        refresh()
    }

    func refresh() {
        guard let records = try? context.fetch(FetchDescriptor<SpendRecord>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )) else { return }

        today = SpendRecord.today(records)
        monthToDate = SpendRecord.monthToDate(records)
        allTime = records.reduce(0) { $0 + $1.usd }
        recentTurns = Array(records.prefix(12))
    }

    func record(model: String, provider: LLMProvider, usage: TokenUsage,
                phase: AgentModelRole, conversationID: String?) {
        let usd = ModelPricing.forModel(model).cost(usage: usage)
        guard usd > 0 else { return }
        context.insert(SpendRecord(model: model, provider: provider, usage: usage,
                                   usd: usd, phase: phase, conversationID: conversationID))
        try? context.save()
        refresh()
    }

    func clear() {
        guard let records = try? context.fetch(FetchDescriptor<SpendRecord>()) else { return }
        for record in records { context.delete(record) }
        try? context.save()
        refresh()
    }
}
