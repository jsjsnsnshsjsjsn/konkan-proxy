//
//  MediaImporter.swift
//  ApexAgent
//
//  Copies picked media into the app's staging directory *without* loading
//  bytes into memory, then probes only the metadata it needs (dimensions,
//  duration) and produces a small thumbnail. This is what lets 15 long videos
//  and 30 photos be staged cheaply.
//

import Foundation
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation

actor MediaImporter {

    enum ImportError: LocalizedError {
        case tooLarge(Int64)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let bytes):
                return "File is \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)), which exceeds the \(ByteCountFormatter.string(fromByteCount: SharedConstants.maxSingleFileBytes, countStyle: .file)) limit."
            case .copyFailed(let detail):
                return "Could not copy the file: \(detail)"
            }
        }
    }

    // MARK: - PhotosPicker

    func importPhotoItem(_ item: PhotosPickerItem) async -> ConversationAttachment? {
        guard let type = item.supportedContentTypes.first else { return nil }
        let kind: SharedMediaKind = SharedConstants.isVideo(type) ? .video
            : (SharedConstants.isImage(type) ? .image : .file)

        do {
            // `.current` gives a file URL for videos (no in-memory load); for
            // images it is also file-backed rather than Data.
            guard let transfer = try await item.loadTransferable(type: StagedFile.self) else { return nil }
            let url = transfer.url

            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            guard (size ?? 0) <= SharedConstants.maxSingleFileBytes else {
                throw ImportError.tooLarge(size ?? 0)
            }

            let displayName = transfer.suggestedName
                ?? "\(kind.rawValue)-\(Int(Date().timeIntervalSince1970)).\(SharedConstants.fileExtension(for: type))"

            return await build(from: url,
                               displayName: displayName,
                               kind: kind,
                               contentType: type.preferredMIMEType ?? "application/octet-stream",
                               byteCount: size ?? 0,
                               copyIntoLifetimeStore: true)
        } catch {
            return nil
        }
    }

    // MARK: - Files app

    func importFile(at sourceURL: URL) async -> ConversationAttachment? {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

        let type = UTType(filenameExtension: sourceURL.pathExtension) ?? .data
        let kind: SharedMediaKind = SharedConstants.isVideo(type) ? .video
            : (SharedConstants.isImage(type) ? .image : .file)

        let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? Int64) ?? 0
        guard (size ?? 0) <= SharedConstants.maxSingleFileBytes else { return nil }

        return await build(from: sourceURL,
                           displayName: sourceURL.lastPathComponent,
                           kind: kind,
                           contentType: type.preferredMIMEType ?? "application/octet-stream",
                           byteCount: size ?? 0,
                           copyIntoLifetimeStore: true)
    }

    // MARK: - Shared staging

    /// Moves/copies the file into the app-group MediaCache with a unique name,
    /// then probes metadata. Returns nil if the destination cannot be created.
    private func build(from source: URL,
                       displayName: String,
                       kind: SharedMediaKind,
                       contentType: String,
                       byteCount: Int64,
                       copyIntoLifetimeStore: Bool) async -> ConversationAttachment? {

        guard let cache = SharedConstants.mediaCacheURL else { return nil }
        let extensionPart = (displayName as NSString).pathExtension
        let destination = cache.appendingPathComponent(
            "\(UUID().uuidString).\(extensionPart.isEmpty ? "dat" : extensionPart)"
        )

        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            // copyItem streams through the kernel; no user-space buffering.
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            return nil
        }

        var attachment = ConversationAttachment(
            displayName: displayName,
            kind: kind,
            contentType: contentType,
            byteCount: byteCount,
            fileURL: destination
        )

        // Metadata, capped so a 30-photo batch does not decode everything.
        switch kind {
        case .image:
            if let size = ImagePipeline.pixelSize(url: destination) {
                attachment.pixelWidth = size.width
                attachment.pixelHeight = size.height
            }
            attachment.thumbnail = ImagePipeline.thumbnail(url: destination, maxEdge: 220)

        case .video:
            if let info = await MediaProbe.inspectVideo(url: destination) {
                attachment.durationSeconds = info.durationSeconds
                attachment.pixelWidth = info.width
                attachment.pixelHeight = info.height
            }
            attachment.thumbnail = await MediaProbe.firstFrame(url: destination)

        case .file:
            break
        }

        _ = copyIntoLifetimeStore
        return attachment
    }
}

// MARK: - Transferable staging

/// A file-backed transferable. Using a file (rather than `Data`) keeps the
/// picker path memory-flat for multi-gigabyte videos.
struct StagedFile: Transferable {

    var url: URL
    var suggestedName: String?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .item) { staged in
            SentTransferredFile(staged.url)
        } importing: { received in
            // The received file is temporary; move it somewhere stable.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("apex-staging-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let destination = directory.appendingPathComponent(received.file.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: received.file, to: destination)
            return StagedFile(url: destination, suggestedName: received.file.lastPathComponent)
        }
    }
}
