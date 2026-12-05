//
//  SharedConstants.swift
//  Shared between ApexAgent, ApexAgentShare and ApexAgentWidget
//
//  Single source of truth for app-group identifiers, hard batch limits and
//  IPC file locations. Any change here propagates to all three targets.
//

import Foundation
import UniformTypeIdentifiers

public enum SharedConstants {

    // MARK: - Identity

    /// Must match the `com.apple.security.application-groups` entitlement
    /// of every target.
    public static let appGroupID = "group.com.apexagent.app"

    public static let urlScheme = "apexagent"

    /// Deep link the Share Extension uses to hand control back to the app.
    public static func importURL(id: String) -> URL {
        URL(string: "\(urlScheme)://import?id=\(id)")!
    }

    // MARK: - Hard batch limits (product requirement)

    public static let maxImages = 30
    public static let maxVideos = 15
    public static let maxFiles  = 10

    /// Maximum size of a single attachment accepted from the Share Extension.
    /// Gemini File API accepts 2 GB per file; we mirror that ceiling so the
    /// on-device pipeline can stream anything it is given.
    public static let maxSingleFileBytes: Int64 = 2 * 1024 * 1024 * 1024

    /// Chunk size used for memory-safe uploads from inside the app.
    public static let uploadChunkBytes = 4 * 1024 * 1024

    // MARK: - App Group layout

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    public static var inboxURL: URL? {
        guard let base = containerURL else { return nil }
        return ensure(base.appendingPathComponent("Inbox", isDirectory: true))
    }

    public static var mediaCacheURL: URL? {
        guard let base = containerURL else { return nil }
        return ensure(base.appendingPathComponent("MediaCache", isDirectory: true))
    }

    public static var artifactURL: URL? {
        guard let base = containerURL else { return nil }
        return ensure(base.appendingPathComponent("Artifacts", isDirectory: true))
    }

    public static var liveStateURL: URL? {
        guard let base = containerURL else { return nil }
        return ensure(base.appendingPathComponent("LiveState", isDirectory: true))
    }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        }
        return url
    }

    // MARK: - Type helpers

    public static func isVideo(_ type: UTType) -> Bool {
        type.conforms(to: .movie) || type.conforms(to: .video)
    }

    public static func isImage(_ type: UTType) -> Bool {
        type.conforms(to: .image)
    }

    public static func fileExtension(for type: UTType) -> String {
        type.preferredFilenameExtension ?? "dat"
    }
}
