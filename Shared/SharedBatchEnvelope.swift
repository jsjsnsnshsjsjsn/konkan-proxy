//
//  SharedBatchEnvelope.swift
//  Shared
//
//  The on-disk contract between the Share Extension and the main app.
//  The extension never talks to the network; it stages files inside the app
//  group and drops a manifest. The app then imports it on next activation.
//

import Foundation

public enum SharedMediaKind: String, Codable, Sendable, CaseIterable {
    case image, video, file

    public var limit: Int {
        switch self {
        case .image: return SharedConstants.maxImages
        case .video: return SharedConstants.maxVideos
        case .file:  return SharedConstants.maxFiles
        }
    }
}

public struct SharedAttachmentDescriptor: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    /// File name *inside the Inbox folder*, not an absolute URL: the app group
    /// path can change between processes.
    public var relativePath: String
    public var displayName: String
    public var kind: SharedMediaKind
    public var contentType: String
    public var byteCount: Int64

    public init(id: String = UUID().uuidString,
                relativePath: String,
                displayName: String,
                kind: SharedMediaKind,
                contentType: String,
                byteCount: Int64) {
        self.id = id
        self.relativePath = relativePath
        self.displayName = displayName
        self.kind = kind
        self.contentType = contentType
        self.byteCount = byteCount
    }

    public func resolvedURL() -> URL? {
        SharedConstants.inboxURL?.appendingPathComponent(relativePath)
    }
}

public struct SharedBatchEnvelope: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var createdAt: Date
    public var sourceApplication: String?
    public var prompt: String?
    public var attachments: [SharedAttachmentDescriptor]

    public init(id: String = UUID().uuidString,
                createdAt: Date = Date(),
                sourceApplication: String? = nil,
                prompt: String? = nil,
                attachments: [SharedAttachmentDescriptor]) {
        self.id = id
        self.createdAt = createdAt
        self.sourceApplication = sourceApplication
        self.prompt = prompt
        self.attachments = attachments
    }

    public var counts: (images: Int, videos: Int, files: Int) {
        (
            attachments.filter { $0.kind == .image }.count,
            attachments.filter { $0.kind == .video }.count,
            attachments.filter { $0.kind == .file }.count
        )
    }

    public var totalBytes: Int64 {
        attachments.reduce(0) { $0 + $1.byteCount }
    }
}

/// Reads/writes envelopes in the shared Inbox. Used by both processes.
public enum SharedInbox {

    public static func write(_ envelope: SharedBatchEnvelope) throws {
        guard let inbox = SharedConstants.inboxURL else {
            throw SharedInboxError.missingAppGroup
        }
        let url = inbox.appendingPathComponent("\(envelope.id).envelope.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    public static func pendingEnvelopes() -> [SharedBatchEnvelope] {
        guard let inbox = SharedConstants.inboxURL,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: nil
              ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return urls
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasSuffix(".envelope.json") }
            .compactMap { url -> SharedBatchEnvelope? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(SharedBatchEnvelope.self, from: data)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    public static func remove(_ envelope: SharedBatchEnvelope, deleteFiles: Bool = true) {
        guard let inbox = SharedConstants.inboxURL else { return }
        if deleteFiles {
            for attachment in envelope.attachments {
                if let url = attachment.resolvedURL() {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        try? FileManager.default.removeItem(
            at: inbox.appendingPathComponent("\(envelope.id).envelope.json")
        )
    }
}

public enum SharedInboxError: LocalizedError {
    case missingAppGroup

    public var errorDescription: String? {
        switch self {
        case .missingAppGroup:
            return "App Group \(SharedConstants.appGroupID) is not available. Enable App Groups for the target and reinstall."
        }
    }
}
