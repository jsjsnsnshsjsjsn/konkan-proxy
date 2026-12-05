//
//  RootView.swift
//  ApexAgent
//
//  Adaptive shell. iPhone: TabView. iPad: NavigationSplitView with a persisted
//  session list, so the tablet layout genuinely uses the extra space instead of
//  stretching a phone UI.
//

import SwiftUI
import SwiftData

struct RootView: View {

    @Environment(AppContainer.self) private var container
    @Environment(AppSettings.self) private var settings
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.modelContext) private var modelContext

    @State private var selection: AppTab = .chat
    @State private var conversationID: String = UUID().uuidString
    @State private var sidebarSelection: String?

    var body: some View {
        @Bindable var settings = settings

        Group {
            if sizeClass == .regular {
                iPadLayout
            } else {
                iPhoneLayout
            }
        }
        .environment(\.layoutDirection, settings.layoutDirection)
        .environment(\.locale, settings.locale)
        .background(Theme.Palette.void.ignoresSafeArea())
        .animation(Theme.Motion.gentle, value: settings.appLanguage)
        .onAppear {
            container.activeConversationID = conversationID
        }
        .onChange(of: conversationID) { _, newValue in
            container.activeConversationID = newValue
        }
    }

    // MARK: - iPhone

    private var iPhoneLayout: some View {
        TabView(selection: $selection) {
            ChatView(conversationID: conversationID)
                .tabItem { Label(L10n.tabChat, systemImage: "sparkles") }
                .tag(AppTab.chat)

            LiveWorkspaceView()
                .tabItem { Label(L10n.tabWorkspace, systemImage: "square.split.2x1") }
                .tag(AppTab.workspace)

            FileVaultView()
                .tabItem { Label(L10n.tabFiles, systemImage: "folder") }
                .tag(AppTab.vault)

            SettingsHubView()
                .tabItem { Label(L10n.tabSettings, systemImage: "slider.horizontal.3") }
                .tag(AppTab.settings)
        }
        .tint(Theme.Palette.brass)
    }

    // MARK: - iPad

    private var iPadLayout: some View {
        NavigationSplitView {
            SessionSidebar(selection: $sidebarSelection, onNewSession: newSession)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
                .background(Theme.Palette.surface)
        } detail: {
            NavigationStack {
                ChatView(conversationID: conversationID)
                    .navigationDestination(for: AppTab.self) { tab in
                        switch tab {
                        case .workspace: LiveWorkspaceView()
                        case .vault: FileVaultView()
                        case .settings: SettingsHubView()
                        case .chat: EmptyView()
                        }
                    }
                    .toolbar {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            NavigationLink(value: AppTab.workspace) {
                                Image(systemName: "square.split.2x1")
                            }
                            NavigationLink(value: AppTab.vault) {
                                Image(systemName: "folder")
                            }
                            NavigationLink(value: AppTab.settings) {
                                Image(systemName: "slider.horizontal.3")
                            }
                        }
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: sidebarSelection) { _, newValue in
            if let newValue { conversationID = newValue }
        }
    }

    private func newSession() {
        let id = UUID().uuidString
        conversationID = id
        sidebarSelection = id
    }
}

// MARK: - Tabs

enum AppTab: Hashable {
    case chat, workspace, vault, settings
}

// MARK: - Sidebar (iPad)

struct SessionSidebar: View {

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Conversation.updatedAt, order: .reverse) private var conversations: [Conversation]
    @Binding var selection: String?
    var onNewSession: () -> Void

    @State private var searchText = ""

    var body: some View {
        List(selection: $selection) {
            Section {
                Button(action: onNewSession) {
                    Label(L10n.newSession, systemImage: "plus.circle.fill")
                        .foregroundStyle(Theme.Palette.brass)
                }
            }

            if filtered.isEmpty {
                Section {
                    Text(L10n.noSessions)
                        .font(Theme.Typography.callout)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            } else {
                Section(L10n.recentSessions) {
                    ForEach(filtered) { conversation in
                        NavigationLink(value: conversation.id) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(conversation.title)
                                    .font(Theme.Typography.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(conversation.updatedAt, format: .relative(presentation: .named))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                            }
                        }
                        .tag(conversation.id)
                    }
                    .onDelete(perform: delete)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.surface)
        .searchable(text: $searchText, prompt: L10n.searchSessions)
        .navigationTitle("ApexAgent")
    }

    private var filtered: [Conversation] {
        guard !searchText.isEmpty else { return conversations }
        return conversations.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets { modelContext.delete(filtered[index]) }
        try? modelContext.save()
    }
}
