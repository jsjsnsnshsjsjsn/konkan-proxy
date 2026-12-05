//
//  SettingsSections.swift
//  ApexAgent
//
//  Tools, router, agent loop, memory, budget and backend settings.
//

import SwiftUI
import SwiftData

// MARK: - Tools

struct ToolsSettingsView: View {

    @Environment(AppContainer.self) private var container

    struct Field: Identifiable {
        var id: String { key.rawValue }
        var key: SecretKey
        var icon: String
        var hint: String
    }

    private let fields: [Field] = [
        Field(key: .githubPAT, icon: "chevron.left.forwardslash.chevron.right",
              hint: "Fine-grained PAT: Contents R/W, Actions R/W, Workflows R/W"),
        Field(key: .tavily, icon: "magnifyingglass", hint: "Search + extraction (tvly-…)"),
        Field(key: .serper, icon: "globe", hint: "Google results (serper.dev)"),
        Field(key: .exa, icon: "sparkle.magnifyingglass", hint: "Neural search (optional)"),
        Field(key: .e2b, icon: "shippingbox", hint: "Code sandbox (e2b.dev)"),
        Field(key: .browserbaseKey, icon: "safari", hint: "Cloud Chromium (browserbase.com)"),
        Field(key: .browserbaseProject, icon: "number", hint: "Browserbase project id"),
        Field(key: .gemini, icon: "photo.badge.arrow.down", hint: "Used for 2 GB video uploads via File API")
    ]

    @State private var drafts: [SecretKey: String] = [:]
    @State private var present: [SecretKey: String] = [:]
    @State private var checkState: [SecretKey: String] = [:]

    var body: some View {
        List {
            Section {
                ForEach(fields) { field in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            Image(systemName: field.icon)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.Palette.brassSoft)
                                .frame(width: 20)
                            Text(field.key.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.Palette.textPrimary)
                            Spacer()
                            if let masked = present[field.key] {
                                Text(masked)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Theme.Palette.success)
                            } else {
                                Text(L10n.notConfigured)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                            }
                        }

                        HStack(spacing: 8) {
                            SecureField(field.hint, text: Binding(
                                get: { drafts[field.key] ?? "" },
                                set: { drafts[field.key] = $0 }
                            ))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(8)
                            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))

                            Button {
                                Task { await save(field.key) }
                            } label: {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Theme.Palette.success)
                                    .padding(8)
                                    .background(Theme.Palette.success.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled((drafts[field.key] ?? "").isEmpty)

                            if present[field.key] != nil {
                                Button {
                                    Task {
                                        await container.secrets.set(nil, for: field.key)
                                        await refresh()
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.Palette.coral)
                                        .padding(8)
                                        .background(Theme.Palette.coral.opacity(0.12), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if let state = checkState[field.key] {
                            Text(state)
                                .font(.system(size: 10))
                                .foregroundStyle(state.hasPrefix("✓") ? Theme.Palette.success : Theme.Palette.coral)
                        }
                    }
                    .padding(.vertical, 3)
                }
            } header: {
                ApexSectionHeader(title: "Tool API keys", subtitle: "Everything is optional — the agent degrades gracefully")
            }

            Section {
                Button {
                    Task { await testGitHub() }
                } label: {
                    Label("Test GitHub connection", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 12.5))
                }
            } header: {
                ApexSectionHeader(title: "Diagnostics")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsTools)
        .task { await refresh() }
    }

    private func refresh() async {
        for field in fields {
            present[field.key] = await container.secrets.maskedValue(for: field.key)
        }
    }

    private func save(_ key: SecretKey) async {
        guard let value = drafts[key], !value.isEmpty else { return }
        await container.secrets.set(value, for: key)
        drafts[key] = ""
        await refresh()
        Haptics.success()
    }

    private func testGitHub() async {
        do {
            let user = try await container.github.authenticatedUser()
            checkState[.githubPAT] = "✓ Connected as \(user.login)"
            Haptics.success()
        } catch {
            checkState[.githubPAT] = error.localizedDescription
            Haptics.error()
        }
    }
}

// MARK: - Model router

struct ModelRouterView: View {

    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Toggle("Role-based routing", isOn: $settings.routerEnabled)
                    .tint(Theme.Palette.brass)
            } footer: {
                Text("Planning uses a heavy reasoning model, execution a fast tool-caller, media batch a multimodal model, and compression a cheap summarizer.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }

            Section {
                modelRow("Planning", binding: $settings.planningModel, icon: "brain")
                modelRow("Execution", binding: $settings.executionModel, icon: "bolt.fill")
                modelRow("Multimodal", binding: $settings.multimodalModel, icon: "photo.stack")
                modelRow("Summarizer", binding: $settings.summarizerModel, icon: "text.compress")
            } header: {
                ApexSectionHeader(title: "Models", subtitle: settings.provider.displayName)
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Temperature")
                            .font(.system(size: 12.5))
                        Spacer()
                        Text(String(format: "%.2f", settings.temperature))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.Palette.brassSoft)
                    }
                    Slider(value: $settings.temperature, in: 0...1, step: 0.05)
                        .tint(Theme.Palette.brass)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsRouter)
    }

    private func modelRow(_ title: String, binding: Binding<String>, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.violet)
                    .frame(width: 18)
                Text(title).font(.system(size: 12.5, weight: .medium))
                Spacer()
            }
            TextField("model id", text: binding)
                .font(.system(size: 11.5, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(7)
                .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 7))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(settings.provider.knownModelIDs, id: \.self) { id in
                        Button {
                            binding.wrappedValue = id
                            Haptics.selection()
                        } label: {
                            Text(id)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(binding.wrappedValue == id
                                                 ? .black.opacity(0.85) : Theme.Palette.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(binding.wrappedValue == id
                                                   ? AnyShapeStyle(Theme.Palette.brassSoft)
                                                   : AnyShapeStyle(Color.white.opacity(0.06)))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - Agent loop

struct AgentSettingsView: View {

    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Stepper(value: $settings.maxIterations, in: 3...40) {
                    HStack {
                        Text("Max iterations")
                        Spacer()
                        Text("\(settings.maxIterations)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.Palette.brassSoft)
                    }
                }

                Toggle("Stream tokens", isOn: $settings.enableStreaming)
                    .tint(Theme.Palette.brass)

                Toggle("Auto-approve safe writes", isOn: $settings.autoApproveSafeTools)
                    .tint(Theme.Palette.brass)

                Toggle("Speak replies aloud", isOn: $settings.speechEnabled)
                    .tint(Theme.Palette.brass)
            } header: {
                ApexSectionHeader(title: "Loop")
            } footer: {
                Text("Destructive and external actions always require approval, regardless of the auto-approve toggle.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }

            Section {
                Toggle("Long-term memory", isOn: $settings.memoryEnabled)
                    .tint(Theme.Palette.brass)
            } header: {
                ApexSectionHeader(title: "Memory")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsAgent)
    }
}

// MARK: - Memory

struct MemorySettingsView: View {

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \MemoryRecord.createdAt, order: .reverse) private var records: [MemoryRecord]

    var body: some View {
        Group {
            if records.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "brain")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Text("Nothing remembered yet")
                        .font(Theme.Typography.callout)
                        .foregroundStyle(Theme.Palette.textSecondary)
                    Text("Preferences and project facts are stored automatically as you work.")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(records) { record in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: record.kind.symbol)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Theme.Palette.brassSoft)
                                Text(record.kind.displayName.uppercased())
                                    .font(.system(size: 9, weight: .bold))
                                    .tracking(1)
                                    .foregroundStyle(Theme.Palette.brassSoft)
                                Spacer()
                                if record.isPinned {
                                    Image(systemName: "pin.fill").font(.system(size: 9))
                                        .foregroundStyle(Theme.Palette.amber)
                                }
                                Text(String(format: "%.0f%%", record.importance * 100))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                            }
                            Text(record.content)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.Palette.textPrimary)
                            Text(record.createdAt, format: .relative(presentation: .named))
                                .font(.system(size: 9.5))
                                .foregroundStyle(Theme.Palette.textTertiary)
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        for index in offsets { modelContext.delete(records[index]) }
                        try? modelContext.save()
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsMemory)
    }
}

// MARK: - Budget

struct BudgetSettingsView: View {

    @Environment(AppContainer.self) private var container
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let ledger = container.estimator

        List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Month to date")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.Palette.textSecondary)
                        Text(String(format: "$%.3f", ledger.monthToDate))
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundStyle(ledger.monthToDate > settings.monthlyBudgetUSD
                                             ? Theme.Palette.coral : Theme.Palette.brassSoft)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Today").font(.system(size: 11)).foregroundStyle(Theme.Palette.textTertiary)
                        Text(String(format: "$%.3f", ledger.today))
                            .font(.system(size: 15, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textPrimary)
                        Text("All time").font(.system(size: 11)).foregroundStyle(Theme.Palette.textTertiary)
                        Text(String(format: "$%.2f", ledger.allTime))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }

                ProgressView(value: min(1, ledger.monthToDate / max(1, settings.monthlyBudgetUSD)))
                    .tint(ledger.monthToDate > settings.monthlyBudgetUSD ? Theme.Palette.coral : Theme.Palette.brass)
            } header: {
                ApexSectionHeader(title: "Spend")
            }

            Section {
                Stepper(value: $settings.monthlyBudgetUSD, in: 1...500, step: 5) {
                    HStack {
                        Text("Monthly budget")
                        Spacer()
                        Text(String(format: "$%.0f", settings.monthlyBudgetUSD))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.Palette.brassSoft)
                    }
                }
                Toggle("Confirm before expensive batches", isOn: $settings.confirmBeforeExpensiveRuns)
                    .tint(Theme.Palette.brass)
            }

            if !ledger.recentTurns.isEmpty {
                Section {
                    ForEach(ledger.recentTurns) { record in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(record.model)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(Theme.Palette.textPrimary)
                                Text("\(record.inputTokens.formatted()) in · \(record.outputTokens.formatted()) out")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                            }
                            Spacer()
                            Text(String(format: "$%.4f", record.usd))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                } header: {
                    ApexSectionHeader(title: "Recent turns")
                }
            }

            Section {
                Button(role: .destructive) {
                    ledger.clear()
                    Haptics.warning()
                } label: {
                    Label("Reset spend ledger", systemImage: "trash")
                        .foregroundStyle(Theme.Palette.coral)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsBudget)
    }
}

// MARK: - Backend

struct BackendSettingsView: View {

    @Environment(AppContainer.self) private var container
    @Environment(AppSettings.self) private var settings

    @State private var baseURL = ""
    @State private var token = ""
    @State private var health: String?
    @State private var checking = false

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Toggle("Prefer self-hosted backend", isOn: $settings.preferSelfHostedBackend)
                    .tint(Theme.Palette.brass)
            } footer: {
                Text("When enabled, search, sandbox, browser, and document conversion route through your own FastAPI server before any third-party API.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }

            Section {
                TextField("https://your-server.example.com", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.system(size: 12, design: .monospaced))

                SecureField("Bearer token (optional but recommended)", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 12, design: .monospaced))

                Button {
                    Task { await save() }
                } label: {
                    Text("Save endpoint").font(.system(size: 13, weight: .semibold))
                }
                .disabled(baseURL.isEmpty)

                Button {
                    Task { await check() }
                } label: {
                    HStack(spacing: 8) {
                        if checking { ProgressView().controlSize(.mini) }
                        Text("Health check").font(.system(size: 13))
                    }
                }
                .disabled(checking)

                if let health {
                    Text(health)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(health.hasPrefix("✓") ? Theme.Palette.success : Theme.Palette.coral)
                }
            } header: {
                ApexSectionHeader(title: "Endpoint", subtitle: "Deploy with the bundled Dockerfile + server.py")
            } footer: {
                Text("Self-host on Fly.io, Render, Cloud Run or any VPS: docker build -t apex-backend . && docker run -p 8000:8000 apex-backend")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsBackend)
        .task {
            baseURL = await container.secrets.value(for: .selfHostedBaseURL) ?? ""
            token = await container.secrets.value(for: .selfHostedToken) ?? ""
        }
    }

    private func save() async {
        await container.secrets.set(baseURL, for: .selfHostedBaseURL)
        await container.secrets.set(token, for: .selfHostedToken)
        // Drop the client's cached endpoint so the next tool call re-resolves.
        await container.selfHosted.invalidate()
        Haptics.success()
    }

    private func check() async {
        checking = true
        defer { checking = false }
        await save()
        do {
            let result = try await container.selfHosted.health()
            let tools = (result.tools ?? []).joined(separator: ", ")
            health = "✓ \(result.status) · v\(result.version ?? "?") · \(tools)"
        } catch {
            health = error.localizedDescription
        }
    }
}

// MARK: - About

struct AboutView: View {

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("ApexAgent")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text("Autonomous execution agent · iPhone & iPad · iOS 17+")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .padding(.vertical, 6)
            }

            Section {
                infoRow("shield.lefthalf.filled", "Human-in-the-loop",
                        "Form submissions, deletions, default-branch pushes and purchases pause for approval.")
                infoRow("key", "Bring your own keys",
                        "All credentials live in the Keychain, never in a database or a log.")
                infoRow("externaldrive", "On-device memory",
                        "Recall runs locally with a hashed vector index — no telemetry.")
                infoRow("lock.shield", "Sandboxed execution",
                        "Code runs in E2B or your own container, never on the device.")
            } header: {
                ApexSectionHeader(title: "Safety model")
            }

            Section {
                // Rendered from the running process, not from documentation:
                // this is how you can tell whether a re-signed build actually
                // received the App Group entitlement.
                infoRow(SharedConstants.hasAppGroup ? "checkmark.shield.fill" : "exclamationmark.shield",
                        "App Group",
                        SharedConstants.hasAppGroup
                        ? "Available — the Share Extension, widget and Live Activity can exchange files."
                        : "Not granted by this signature. Files stay private to the app; the Share Extension and widget cannot hand work over. Re-sign with a profile that includes the App Group, or use an unsigned build with TrollStore.")
                infoRow(SharedConstants.hasURLScheme ? "link" : "link.badge.plus",
                        "URL scheme",
                        SharedConstants.hasURLScheme
                        ? "apexagent:// is registered — the Share Extension can reopen the app."
                        : "Not registered by this signature. The Share Extension hands over through the App Group only.")
                infoRow("app.badge.checkmark", "Unsigned .ipa",
                        "build-ipa.yml produces a sideloadable build. Use TrollStore (no resign) or AltStore/Sideloadly.")
                infoRow("signature", "Signed builds",
                        "Set repository variable ENABLE_SIGNED_BUILD=true and add your certificate secrets.")
            } header: {
                ApexSectionHeader(title: "Distribution")
            }

            Section {
                Text("Version 1.0.0 · Built with Swift 6, SwiftUI, SwiftData, Swift Concurrency")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle("About")
    }

    private func infoRow(_ icon: String, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.brassSoft)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(body)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}
