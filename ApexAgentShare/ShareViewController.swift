//
//  ShareViewController.swift
//  ApexAgentShare
//
//  Receives up to 30 images, 15 videos and 10 files from Photos / Files / any
//  app. It never touches the network: files are copied into the app group and a
//  manifest is written, then the host app imports them on next activation.
//
//  UI is intentionally minimal (a glass sheet with counts and one action) so it
//  feels like part of iOS rather than a separate app.
//

import UIKit
import SwiftUI
import UniformTypeIdentifiers
import MobileCoreServices

// MARK: - Entry point

final class ShareViewController: UIViewController {

    private var hosting: UIHostingController<ShareSheetView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let model = ShareImportModel()
        let sheet = ShareSheetView(model: model,
                                   onCancel: { [weak self] in self?.cancel() },
                                   onFinish: { [weak self] in self?.complete() })
        let controller = UIHostingController(rootView: sheet)
        controller.view.backgroundColor = .clear
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        hosting = controller

        Task { await model.collect(from: extensionContext) }
    }

    private func complete() {
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }

    private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(
            domain: "com.apexagent.share", code: NSUserCancelledError
        ))
    }
}

// MARK: - Import model

@MainActor
final class ShareImportModel: ObservableObject {

    @Published var stage: Stage = .collecting
    @Published var images: Int = 0
    @Published var videos: Int = 0
    @Published var files: Int = 0
    @Published var bytes: Int64 = 0
    @Published var message: String = "Reading attachments…"
    @Published var skipped: Int = 0
    @Published var envelopeID: String?

    enum Stage {
        case collecting, ready, failed
    }

    private var descriptors: [SharedAttachmentDescriptor] = []
    private var sourceApp: String?

    var total: Int { images + videos + files }
    var isReady: Bool { stage == .ready }

    var summary: String {
        var parts: [String] = []
        if images > 0 { parts.append("\(images) image\(images == 1 ? "" : "s")") }
        if videos > 0 { parts.append("\(videos) video\(videos == 1 ? "" : "s")") }
        if files > 0 { parts.append("\(files) file\(files == 1 ? "" : "s")") }
        return parts.isEmpty ? "Nothing to send" : parts.joined(separator: " · ")
    }

    // MARK: Collection

    func collect(from context: NSExtensionContext?) async {
        guard let context,
              let items = context.inputItems as? [NSExtensionItem] else {
            stage = .failed
            message = "Nothing was shared."
            return
        }

        sourceApp = items.first?.attributedContentText?.string

        for item in items {
            guard let providers = item.attachments else { continue }
            for provider in providers {
                await ingest(provider)
            }
        }

        if images == 0 && videos == 0 && files == 0 {
            stage = .failed
            message = "No supported attachments found. Share images, videos or documents."
            return
        }
        stage = .ready
        message = "Ready to hand to ApexAgent"
    }

    private func ingest(_ provider: NSItemProvider) async {
        guard let type = preferredType(for: provider) else { return }

        let kind: SharedMediaKind = SharedConstants.isVideo(type) ? .video
            : (SharedConstants.isImage(type) ? .image : .file)

        // Enforce the product limits before we copy a single byte.
        switch kind {
        case .image where images >= SharedConstants.maxImages:
            skipped += 1; return
        case .video where videos >= SharedConstants.maxVideos:
            skipped += 1; return
        case .file where files >= SharedConstants.maxFiles:
            skipped += 1; return
        default: break
        }

        guard let inbox = SharedConstants.inboxURL else {
            stage = .failed
            message = "App Group \(SharedConstants.appGroupID) is unavailable."
            return
        }

        let extensionPart = SharedConstants.fileExtension(for: type)
        let relativePath = "\(UUID().uuidString).\(extensionPart)"
        let destination = inbox.appendingPathComponent(relativePath)

        do {
            let copiedSize = try await copy(provider: provider, type: type, to: destination)
            guard copiedSize <= SharedConstants.maxSingleFileBytes else {
                try? FileManager.default.removeItem(at: destination)
                skipped += 1
                return
            }

            switch kind {
            case .image: images += 1
            case .video: videos += 1
            case .file: files += 1
            }
            bytes += copiedSize

            descriptors.append(SharedAttachmentDescriptor(
                relativePath: relativePath,
                displayName: provider.suggestedName ?? "shared-\(descriptors.count + 1).\(extensionPart)",
                kind: kind,
                contentType: type.preferredMIMEType ?? "application/octet-stream",
                byteCount: copiedSize
            ))
            message = summary
        } catch {
            skipped += 1
        }
    }

    private func preferredType(for provider: NSItemProvider) -> UTType? {
        let candidates = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        // Prefer a concrete movie/image over generic data.
        if let movie = candidates.first(where: { $0.conforms(to: .movie) }) { return movie }
        if let image = candidates.first(where: { $0.conforms(to: .image) }) { return image }
        if let pdf = candidates.first(where: { $0.conforms(to: .pdf) }) { return pdf }
        return candidates.first(where: { !$0.conforms(to: .data) }) ?? candidates.first
    }

    /// Copies via a file representation when available (constant memory), and
    /// only falls back to `Data` for providers that cannot produce a file.
    private func copy(provider: NSItemProvider, type: UTType, to destination: URL) async throws -> Int64 {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || provider.hasItemConformingToTypeIdentifier(type.identifier) {

            if let url = try? await loadFileRepresentation(provider: provider, type: type) {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                // Move when possible (same volume), copy otherwise.
                do {
                    try FileManager.default.moveItem(at: url, to: destination)
                } catch {
                    try FileManager.default.copyItem(at: url, to: destination)
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
                return size ?? 0
            }
        }

        let data = try await loadData(provider: provider, type: type)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return Int64(data.count)
    }

    private func loadFileRepresentation(provider: NSItemProvider, type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url else {
                    continuation.resume(throwing: NSError(domain: "share", code: 1))
                    return
                }
                // The URL is valid only inside this callback: move it out now.
                let staging = FileManager.default.temporaryDirectory
                    .appendingPathComponent("share-\(UUID().uuidString)-\(url.lastPathComponent)")
                do {
                    try FileManager.default.copyItem(at: url, to: staging)
                    continuation.resume(returning: staging)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func loadData(provider: NSItemProvider, type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: NSError(domain: "share", code: 2))
                }
            }
        }
    }

    // MARK: Finish

    func commit() async -> Bool {
        guard stage == .ready, !descriptors.isEmpty else { return false }
        let envelope = SharedBatchEnvelope(
            sourceApplication: sourceApp,
            prompt: nil,
            attachments: descriptors
        )
        do {
            try SharedInbox.write(envelope)
            envelopeID = envelope.id
            return true
        } catch {
            stage = .failed
            message = error.localizedDescription
            return false
        }
    }
}

// MARK: - UI

struct ShareSheetView: View {

    @ObservedObject var model: ShareImportModel
    var onCancel: () -> Void
    var onFinish: () -> Void

    private let surface = Color(hex: 0x0B0D10)
    private let brass = Color(hex: 0xC9A227)
    private let brassSoft = Color(hex: 0xE8C764)
    private let textPrimary = Color(hex: 0xF5F6F7)
    private let textSecondary = Color(hex: 0x9BA3AE)
    private let textTertiary = Color(hex: 0x646C77)

    var body: some View {
        VStack(spacing: 16) {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .frame(width: 36, height: 4)
                .padding(.top, 10)

            header
            counters

            if model.skipped > 0 {
                Text("\(model.skipped) item(s) skipped — limits or size")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(hex: 0xFFB454))
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        if await model.commit() { onFinish() }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                        Text("Send to ApexAgent")
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(
                        LinearGradient(colors: [brassSoft, brass], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                    )
                    .opacity(model.isReady ? 1 : 0.4)
                }
                .buttonStyle(.plain)
                .disabled(!model.isReady)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surface)
    }

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(brass.opacity(0.16))
                    .frame(width: 42, height: 42)
                Image(systemName: "sparkles")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(brassSoft)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("ApexAgent")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(textPrimary)
                Text(model.message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(textSecondary)
                    .lineLimit(2)
            }
            Spacer()
        }
    }

    private var counters: some View {
        HStack(spacing: 8) {
            counter("photo", model.images, SharedConstants.maxImages)
            counter("video", model.videos, SharedConstants.maxVideos)
            counter("doc", model.files, SharedConstants.maxFiles)
        }
    }

    private func counter(_ symbol: String, _ count: Int, _ limit: Int) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(count > 0 ? brassSoft : textTertiary)
            Text("\(count)")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(count > 0 ? textPrimary : textTertiary)
            Text("/ \(limit)")
                .font(.system(size: 9))
                .foregroundStyle(textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
