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

    /// The shared App Group container.
    ///
    /// Returns nil when the app was signed without the App Groups entitlement —
    /// which is what happens when a build is re-signed with a free Apple ID
    /// (ESign, AltStore, Sideloadly). Every caller must therefore treat these
    /// URLs as optional and fall back to a private directory; the app has to
    /// keep working, it just loses cross-process sharing.
    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// True when the App Group is actually available in this process.
    /// The Settings screen surfaces this so the limitation is visible rather
    /// than mysterious.
    public static var hasAppGroup: Bool { containerURL != nil }

    /// Private fallback used when the App Group is unavailable.
    ///
    /// `Application Support` is the correct home for app-owned content that is
    /// not user-facing: it is backed up, excluded from the Caches purge, and
    /// needs no extra entitlement.
    static func fallbackDirectory(_ name: String) -> URL? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        return ensure(support.appendingPathComponent(name, isDirectory: true))
    }

    /// App Group directory when available, otherwise the private fallback.
    static func directory(group name: String, fallback: String? = nil) -> URL? {
        if let base = containerURL {
            return ensure(base.appendingPathComponent(name, isDirectory: true))
        }
        return fallbackDirectory(fallback ?? name)
    }

    public static var inboxURL: URL? {
        directory(group: "Inbox")
    }

    public static var mediaCacheURL: URL? {
        directory(group: "MediaCache", fallback: "Caches/MediaCache")
    }

    public static var artifactURL: URL? {
        directory(group: "Artifacts")
    }

    public static var liveStateURL: URL? {
        directory(group: "LiveState", fallback: "LiveState")
    }

    /// Whether a URL scheme exists at all. `CFBundleURLTypes` is dropped when a
    /// build is re-signed, so `importURL` must not be force-unwrapped.
    public static var hasURLScheme: Bool {
        guard let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        else { return false }
        return types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(urlScheme) == true }
    }

    /// Deep link back into the app, or nil when the scheme is not registered.
    public static func importURL(id: String) -> URL? {
        guard hasURLScheme else { return nil }
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&?#+="))
        let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        return URL(string: "\(urlScheme)://import?id=\(encoded)")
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
