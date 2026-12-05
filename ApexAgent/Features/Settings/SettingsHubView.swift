//
//  SettingsHubView.swift
//  ApexAgent
//
//  The BYOK control room. Six sections, each self-contained:
//    Providers · Tools · Model Router · Agent · Memory · Budget & Backend
//
//  Secrets are written straight to the Keychain; the UI only ever reads masked
//  values. Health checks verify a key before the user leaves the screen.
//

import SwiftUI
import SwiftData

struct SettingsHubView: View {

    @Environment(AppContainer.self) private var container
    @Environment(AppSettings.self) private var settings

    var body: some View {
        NavigationStack {
            List {
                Section {
                    languagePicker
                    providerSummary
                } header: {
                    ApexSectionHeader(title: "Identity", subtitle: "Language and active model provider")
                }

                Section {
                    NavigationLink {
                        ProvidersView()
                    } label: {
                        settingsRow(icon: "brain.head.profile", title: L10n.settingsProviders,
                                    subtitle: "OpenAI · Claude · Gemini · DeepSeek · Custom")
                    }
                    NavigationLink {
                        ToolsSettingsView()
                    } label: {
                        settingsRow(icon: "wrench.and.screwdriver", title: L10n.settingsTools,
                                    subtitle: "GitHub · Search · Sandbox · Browser")
                    }
                    NavigationLink {
                        ModelRouterView()
                    } label: {
                        settingsRow(icon: "arrow.triangle.branch", title: L10n.settingsRouter,
                                    subtitle: settings.routerEnabled ? "Role-based routing on" : "Single model mode")
                    }
                    NavigationLink {
                        BackendSettingsView()
                    } label: {
                        settingsRow(icon: "server.rack", title: L10n.settingsBackend,
                                    subtitle: "Optional FastAPI execution engine")
                    }
                } header: {
                    ApexSectionHeader(title: "Engine")
                }

                Section {
                    NavigationLink {
                        AgentSettingsView()
                    } label: {
                        settingsRow(icon: "gearshape.2", title: L10n.settingsAgent,
                                    subtitle: "\(settings.maxIterations) max steps · \(settings.enableStreaming ? "streaming" : "buffered")")
                    }
                    NavigationLink {
                        MemorySettingsView()
                    } label: {
                        settingsRow(icon: "externaldrive.badge.timemachine", title: L10n.settingsMemory,
                                    subtitle: settings.memoryEnabled ? "Long-term recall on" : "Off")
                    }
                    NavigationLink {
                        BudgetSettingsView()
                    } label: {
                        settingsRow(icon: "creditcard", title: L10n.settingsBudget,
                                    subtitle: String(format: "$%.2f this month", container.estimator.monthToDate))
                    }
                } header: {
                    ApexSectionHeader(title: "Control")
                }

                Section {
                    NavigationLink {
                        AboutView()
                    } label: {
                        settingsRow(icon: "info.circle", title: "About & Safety",
                                    subtitle: "Permissions, data handling, sideloading")
                    }
                    Button(role: .destructive) {
                        Task {
                            await container.secrets.wipeAll()
                            Haptics.warning()
                        }
                    } label: {
                        Label("Remove all API keys", systemImage: "key.slash")
                            .foregroundStyle(Theme.Palette.coral)
                    }
                } header: {
                    ApexSectionHeader(title: "Danger zone")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.Palette.void)
            .listStyle(.insetGrouped)
            .navigationTitle(L10n.tabSettings)
        }
    }

    // MARK: Rows

    private var languagePicker: some View {
        HStack {
            settingsRow(icon: "globe", title: L10n.settingsLanguage,
                        subtitle: settings.appLanguage.displayName)
            Spacer()
            Picker("", selection: Binding(
                get: { settings.appLanguage },
                set: { newValue in
                    withAnimation(Theme.Motion.gentle) { settings.appLanguage = newValue }
                    Haptics.selection()
                }
            )) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
    }

    private var providerSummary: some View {
        HStack {
            settingsRow(icon: "cpu", title: "Provider", subtitle: settings.provider.displayName)
            Spacer()
            StatusChip(text: settings.provider.shortName, systemImage: "checkmark.seal", tone: .brass)
        }
    }

    private func settingsRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.Palette.brassSoft)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.Typography.callout.weight(.medium))
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Providers

struct ProvidersView: View {

    @Environment(AppSettings.self) private var settings
    @Environment(AppContainer.self) private var container

    @State private var selected: LLMProvider = .anthropic
    @State private var draftKey = ""
    @State private var customBaseURL = ""
    @State private var masked: String?
    @State private var status: KeyStatus = .unknown

    enum KeyStatus {
        case unknown, checking, valid(String), invalid(String), empty
    }

    var body: some View {
        List {
            Section {
                Picker("Provider", selection: $selected) {
                    ForEach(LLMProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                ApexSectionHeader(title: "Choose provider")
            }

            Section {
                SecureField(selected.secretKey.displayName, text: $draftKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))

                if selected == .custom {
                    TextField("https://your-gateway.example.com/v1", text: $customBaseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 12, design: .monospaced))
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await saveAndVerify() }
                    } label: {
                        Text("Save & verify").font(.system(size: 13, weight: .semibold))
                    }
                    .disabled(draftKey.isEmpty)

                    Button {
                        Task {
                            await container.secrets.set(nil, for: selected.secretKey)
                            draftKey = ""
                            await refresh()
                            Haptics.warning()
                        }
                    } label: {
                        Text("Remove").font(.system(size: 13)).foregroundStyle(Theme.Palette.coral)
                    }
                    .disabled(masked == nil)
                }

                statusRow
            } header: {
                ApexSectionHeader(title: "API key",
                                  subtitle: "Stored only in the iOS Keychain on this device")
            } footer: {
                Text("Keys are never logged, never synced to iCloud, and only sent to the provider you select.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.void)
        .navigationTitle(L10n.settingsProviders)
        .task { await refresh() }
        .onChange(of: selected) { _, _ in
            draftKey = ""
            Task { await refresh() }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch status {
        case .unknown:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Verifying key…").font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
            }
        case .valid(let detail):
            Label(detail, systemImage: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.Palette.success)
        case .invalid(let detail):
            Label(detail, systemImage: "xmark.octagon.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.Palette.coral)
        case .empty:
            Text(L10n.notConfigured)
                .font(.system(size: 11))
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

    private func refresh() async {
        masked = await container.secrets.maskedValue(for: selected.secretKey)
        customBaseURL = await container.secrets.value(for: .customLLMBaseURL) ?? ""
        status = masked == nil ? .empty : .unknown
    }

    private func saveAndVerify() async {
        status = .checking
        if selected == .custom {
            await container.secrets.set(customBaseURL, for: .customLLMBaseURL)
        }
        let saved = await container.secrets.set(draftKey, for: selected.secretKey)
        guard saved else {
            status = .invalid("Keychain write failed. Reinstall and try again.")
            return
        }
        draftKey = ""
        masked = await container.secrets.maskedValue(for: selected.secretKey)

        do {
            let client = try await LLMClientFactory.make(provider: selected, secrets: container.secrets)
            let probe = LLMRequest(
                model: settings.provider == selected ? settings.executionModel : selected.defaultExecutionModel,
                system: "Reply with the single word OK.",
                messages: [.user("ping")],
                temperature: 0,
                maxTokens: 8,
                stream: false
            )
            let (message, _) = try await client.complete(probe)
            status = .valid("Verified · \(message.text.prefix(24))")
            if settings.provider != selected {
                settings.applyProviderDefaults(selected)
            }
            Haptics.success()
        } catch {
            status = .invalid(error.localizedDescription)
            Haptics.error()
        }
    }
}
