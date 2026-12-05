//
//  FileVaultView.swift
//  ApexAgent
//
//  Everything the agent has produced: filterable by kind, searchable, with
//  QuickLook preview, share sheet export and swipe-to-delete. Files live in the
//  app-group vault so the Share Extension and widget can see them too.
//

import SwiftUI
import SwiftData
import QuickLook
import UIKit

struct FileVaultView: View {

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ArtifactRecord.createdAt, order: .reverse) private var artifacts: [ArtifactRecord]

    @State private var filter: VaultFilter = .all
    @State private var searchText = ""
    @State private var previewTarget: ArtifactRecord?
    @State private var shareTarget: ArtifactRecord?

    enum VaultFilter: String, CaseIterable, Identifiable {
        case all, documents, sheets, decks, archives, code, media, ipa
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "All"
            case .documents: return "Documents"
            case .sheets: return "Sheets"
            case .decks: return "Decks"
            case .archives: return "Archives"
            case .code: return "Code"
            case .media: return "Media"
            case .ipa: return "IPA"
            }
        }

        func matches(_ kind: ArtifactKind) -> Bool {
            switch self {
            case .all: return true
            case .documents: return [.pdf, .word, .markdown].contains(kind)
            case .sheets: return [.excel, .csv].contains(kind)
            case .decks: return kind == .powerpoint
            case .archives: return kind == .zip
            case .code: return [.code, .json, .html].contains(kind)
            case .media: return [.image, .video].contains(kind)
            case .ipa: return kind == .ipa
            }
        }
    }

    private var filtered: [ArtifactRecord] {
        artifacts.filter { record in
            filter.matches(record.kind)
                && (searchText.isEmpty || record.fileName.localizedCaseInsensitiveContains(searchText))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(VaultFilter.allCases) { item in
                        Button {
                            withAnimation(Theme.Motion.snappy) { filter = item }
                            Haptics.selection()
                        } label: {
                            Text(item.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(filter == item ? .black.opacity(0.85) : Theme.Palette.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(filter == item
                                                   ? AnyShapeStyle(Theme.Gradients.brass)
                                                   : AnyShapeStyle(Color.white.opacity(0.06)))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            if filtered.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(filtered) { artifact in
                            ArtifactRow(artifact: artifact,
                                        onPreview: { previewTarget = artifact },
                                        onShare: { shareTarget = artifact })
                                .contextMenu {
                                    Button {
                                        previewTarget = artifact
                                    } label: { Label(L10n.preview, systemImage: "eye") }

                                    Button {
                                        shareTarget = artifact
                                    } label: { Label(L10n.share, systemImage: "square.and.arrow.up") }

                                    Button(role: .destructive) {
                                        delete(artifact)
                                    } label: { Label(L10n.delete, systemImage: "trash") }
                                }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                }
            }
        }
        .background(Theme.Palette.void)
        .navigationTitle(L10n.tabFiles)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search files")
        .sheet(item: $previewTarget) { artifact in
            if let url = artifact.fileURL {
                QuickLookSheet(url: url, title: artifact.fileName)
            }
        }
        .sheet(item: $shareTarget) { artifact in
            if let url = artifact.fileURL {
                ShareSheet(items: [url])
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Theme.Palette.textTertiary)
            Text(L10n.vaultEmpty)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            Text("Ask the agent for a PDF, spreadsheet, deck, ZIP or .ipa and it appears here.")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func delete(_ artifact: ArtifactRecord) {
        if let url = artifact.fileURL { try? FileManager.default.removeItem(at: url) }
        modelContext.delete(artifact)
        try? modelContext.save()
        Haptics.warning()
    }
}

// MARK: - Row

struct ArtifactRow: View {

    let artifact: ArtifactRecord
    var onPreview: () -> Void
    var onShare: (() -> Void)? = nil

    var body: some View {
        Button(action: onPreview) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(tint.opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: artifact.kind.symbol)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(tint)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(artifact.fileName)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .file))
                        Text("·")
                        Text(artifact.createdAt, format: .relative(presentation: .named))
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.Palette.textTertiary)
                }

                Spacer(minLength: 0)

                if let onShare {
                    Button {
                        onShare()
                        Haptics.selection()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .padding(8)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.Palette.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var tint: Color {
        switch artifact.kind {
        case .pdf: return Theme.Palette.coral
        case .word: return Theme.Palette.teal
        case .excel, .csv: return Theme.Palette.success
        case .powerpoint: return Theme.Palette.amber
        case .zip: return Theme.Palette.violet
        case .ipa: return Theme.Palette.brassSoft
        case .image, .video: return Theme.Palette.teal
        default: return Theme.Palette.textSecondary
        }
    }
}

// MARK: - QuickLook

struct QuickLookSheet: UIViewControllerRepresentable {

    let url: URL
    var title: String

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.title = title
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Share sheet

struct ShareSheet: UIViewControllerRepresentable {

    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
