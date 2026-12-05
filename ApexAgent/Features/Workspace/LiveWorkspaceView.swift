//
//  LiveWorkspaceView.swift
//  ApexAgent
//
//  The split workspace: Chat | Terminal | Browser | Files, all fed by the same
//  AgentEngine event stream. On iPad the browser and terminal can show side by
//  side; on iPhone they are segmented tabs.
//

import SwiftUI
import SwiftData

struct LiveWorkspaceView: View {

    @Environment(AgentEngine.self) private var engine
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var tab: WorkspaceTab = .terminal

    enum WorkspaceTab: String, CaseIterable, Identifiable {
        case terminal, browser, artifacts, chat
        var id: String { rawValue }

        var title: String {
            switch self {
            case .terminal: return L10n.workspaceTerminal
            case .browser: return L10n.workspaceBrowser
            case .artifacts: return L10n.workspaceFiles
            case .chat: return L10n.workspaceChat
            }
        }

        var symbol: String {
            switch self {
            case .terminal: return "terminal"
            case .browser: return "safari"
            case .artifacts: return "shippingbox"
            case .chat: return "bubble.left.and.bubble.right"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(WorkspaceTab.allCases) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.Palette.surface)

            Divider().overlay(Theme.Palette.hairline)

            Group {
                switch tab {
                case .terminal:
                    if sizeClass == .regular {
                        HStack(spacing: 0) {
                            TerminalPane()
                            Divider().overlay(Theme.Palette.hairline)
                            BrowserPane()
                        }
                    } else {
                        TerminalPane()
                    }
                case .browser:
                    BrowserPane()
                case .artifacts:
                    ArtifactsPane()
                case .chat:
                    LiveChatColumn()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.Palette.void)
        }
        .navigationTitle(L10n.tabWorkspace)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Terminal

struct TerminalPane: View {

    @Environment(AgentEngine.self) private var engine
    @State private var autoScroll = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if engine.terminalLines.isEmpty {
                        placeholder
                    }
                    ForEach(engine.terminalLines) { line in
                        HStack(alignment: .top, spacing: 7) {
                            Text(timestamp(line.timestamp))
                                .font(.system(size: 8.5, design: .monospaced))
                                .foregroundStyle(Theme.Palette.textTertiary.opacity(0.7))
                            Text(line.text)
                                .font(Theme.Typography.monoSmall)
                                .foregroundStyle(color(for: line.stream))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(line.id)
                    }
                }
                .padding(12)
            }
            .environment(\.layoutDirection, .leftToRight)
            .onChange(of: engine.terminalLines.count) { _, _ in
                guard autoScroll, let last = engine.terminalLines.last else { return }
                withAnimation(.linear(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .background(Color(hex: 0x060708))
        .overlay(alignment: .topTrailing) {
            if !engine.terminalLines.isEmpty {
                Button {
                    autoScroll.toggle()
                } label: {
                    Image(systemName: autoScroll ? "arrow.down.to.line" : "pause")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(autoScroll ? Theme.Palette.teal : Theme.Palette.textTertiary)
                        .padding(6)
                        .background(Color.black.opacity(0.6), in: Circle())
                }
                .padding(8)
            }
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("$ apexagent").foregroundStyle(Theme.Palette.success)
            Text("// \(L10n.noTerminalOutput)").foregroundStyle(Theme.Palette.textTertiary)
        }
        .font(Theme.Typography.monoSmall)
        .padding(.top, 8)
    }

    private func color(for stream: TerminalStream) -> Color {
        switch stream {
        case .stdout: return Color(hex: 0xC8D2DC)
        case .stderr: return Theme.Palette.coral
        case .system: return Theme.Palette.brassSoft
        }
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

// MARK: - Browser

struct BrowserPane: View {

    @Environment(AgentEngine.self) private var engine
    @State private var selectedFrame: AgentEngine.BrowserFrame?

    private var frames: [AgentEngine.BrowserFrame] { Array(engine.browserFrames.reversed()) }

    var body: some View {
        VStack(spacing: 0) {
            if let frame = selectedFrame ?? frames.first {
                browserChrome(frame)
                ScrollView([.horizontal, .vertical]) {
                    if let image = UIImage(data: frame.image) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .padding(10)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "safari")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Text(L10n.noBrowserFrames)
                        .font(Theme.Typography.callout)
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Text("Ask the agent to browse a site and viewport frames stream here.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.textTertiary.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if frames.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(frames) { frame in
                            Button {
                                selectedFrame = frame
                                Haptics.selection()
                            } label: {
                                if let image = UIImage(data: frame.image) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 66, height: 46)
                                        .clipShape(RoundedRectangle(cornerRadius: 7))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7)
                                                .strokeBorder((selectedFrame?.id ?? frames.first?.id) == frame.id
                                                              ? Theme.Palette.brass : Theme.Palette.hairline,
                                                              lineWidth: 1.5)
                                        )
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .background(Theme.Palette.surface)
            }
        }
    }

    private func browserChrome(_ frame: AgentEngine.BrowserFrame) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(Theme.Palette.coral.opacity(0.7)).frame(width: 8, height: 8)
                Circle().fill(Theme.Palette.amber.opacity(0.7)).frame(width: 8, height: 8)
                Circle().fill(Theme.Palette.success.opacity(0.7)).frame(width: 8, height: 8)
                Spacer()
                Text(frame.action)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
            Text(frame.url)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .environment(\.layoutDirection, .leftToRight)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.Palette.surface)
    }
}

// MARK: - Artifacts

struct ArtifactsPane: View {

    @Query(sort: \ArtifactRecord.createdAt, order: .reverse) private var artifacts: [ArtifactRecord]
    @State private var previewTarget: ArtifactRecord?

    var body: some View {
        Group {
            if artifacts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Text(L10n.vaultEmpty)
                        .font(Theme.Typography.callout)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(artifacts) { artifact in
                            ArtifactRow(artifact: artifact) { previewTarget = artifact }
                        }
                    }
                    .padding(14)
                }
            }
        }
        .sheet(item: $previewTarget) { artifact in
            if let url = artifact.fileURL {
                QuickLookSheet(url: url, title: artifact.fileName)
            }
        }
    }
}

// MARK: - Live chat column (iPad split)

struct LiveChatColumn: View {

    @Environment(AgentEngine.self) private var engine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let plan = engine.plan {
                    PlanRail(plan: plan, progress: plan.progress)
                }
                ForEach(engine.activity) { activity in
                    ToolActivityRow(activity: activity)
                }
                if !engine.streamingText.isEmpty {
                    MarkdownRenderer(markdown: engine.streamingText, isStreaming: engine.state.isActive)
                }
            }
            .padding(14)
        }
    }
}
