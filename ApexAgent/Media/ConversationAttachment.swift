//
//  ConversationAttachment.swift
//  ApexAgent
//
//  In-app representation of a file the user attached. Files always live on
//  disk (app group Inbox or the app's Caches dir); this struct only carries
//  metadata plus a relative path, so it is cheap to pass around and safe to
//  keep in arrays of 55 items without any memory pressure.
//

import Foundation
import UniformTypeIdentifiers

struct ConversationAttachment: Identifiable, Hashable, Sendable {
    var id: String
    var displayName: String
    var kind: SharedMediaKind
    var contentType: String
    var byteCount: Int64
    /// Absolute on-disk location. Valid for the process lifetime.
    var fileURL: URL
    /// Optional measured media duration in seconds (video/audio).
    var durationSeconds: Double?
    var pixelWidth: Int?
    var pixelHeight: Int?
    /// Thumbnail JPEG for the bubble (images only, ~200px).
    var thumbnail: Data?
    /// Set once the file has been uploaded to a provider (Gemini File API).
    var remoteURI: String?

    init(id: String = UUID().uuidString,
         displayName: String,
         kind: SharedMediaKind,
         contentType: String,
         byteCount: Int64,
         fileURL: URL,
         durationSeconds: Double? = nil,
         pixelWidth: Int? = nil,
         pixelHeight: Int? = nil,
         thumbnail: Data? = nil,
         remoteURI: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.contentType = contentType
        self.byteCount = byteCount
        self.fileURL = fileURL
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.thumbnail = thumbnail
        self.remoteURI = remoteURI
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    var symbol: String {
        switch kind {
        case .image: return "photo"
        case .video: return "video"
        case .file: return ArtifactKind.infer(from: displayName, mimeType: contentType).symbol
        }
    }

    static func fromShared(_ descriptor: SharedAttachmentDescriptor) -> ConversationAttachment? {
        guard let url = descriptor.resolvedURL(),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return ConversationAttachment(
            id: descriptor.id,
            displayName: descriptor.displayName,
            kind: descriptor.kind,
            contentType: descriptor.contentType,
            byteCount: descriptor.byteCount,
            fileURL: url
        )
    }
}

// MARK: - Collection stats

extension Array where Element == ConversationAttachment {
    var imageCount: Int { filter { $0.kind == .image }.count }
    var videoCount: Int { filter { $0.kind == .video }.count }
    var fileCount: Int { filter { $0.kind == .file }.count }
    var totalBytes: Int64 { reduce(0) { $0 + $1.byteCount } }

    func respectingLimits() -> [ConversationAttachment] {
        let images = filter { $0.kind == .image }.prefix(SharedConstants.maxImages)
        let videos = filter { $0.kind == .video }.prefix(SharedConstants.maxVideos)
        let files = filter { $0.kind == .file }.prefix(SharedConstants.maxFiles)
        return Array(images) + Array(videos) + Array(files)
    }
}
