//
//  FileFactory.swift
//  ApexAgent
//
//  Universal file generator. Everything is produced natively (no server round
//  trip) so the tool works offline except for PDF, which prefers server-side
//  WeasyPrint when available and falls back to the on-device renderer.
//
//  Outputs: PDF, DOCX, XLSX, PPTX, CSV, JSON, Markdown, HTML, plain text,
//  ZIP (with real deflate), and Swift/Python/JS project trees.
//

import Foundation
import UIKit

final actor FileFactory {

    struct GeneratedArtifact: Sendable, Identifiable {
        var id = UUID().uuidString
        var fileName: String
        var mimeType: String
        var relativePath: String
        var byteCount: Int64
        var createdAt: Date
        var preview: String

        var absoluteURL: URL? {
            SharedConstants.artifactURL?.appendingPathComponent(relativePath)
        }
    }

    private(set) var recentArtifacts: [GeneratedArtifact] = []
    private let selfHosted: SelfHostedClient
    private let settings: AppSettings

    init(settings: AppSettings, selfHosted: SelfHostedClient) {
        self.settings = settings
        self.selfHosted = selfHosted
    }

    // MARK: - Public API

    /// Generates a file from a spec. `format` is inferred from the filename
    /// extension when omitted, so the model can simply say "report.pdf".
    func generate(
        fileName rawName: String,
        format rawFormat: String?,
        content: String,
        title: String?,
        options: Options = Options()
    ) async throws -> GeneratedArtifact {

        let (name, format) = Self.resolveName(rawName, rawFormat)
        guard let directory = SharedConstants.artifactURL else {
            throw FileFactoryError.noVault
        }

        let safeName = Self.sanitise(name)
        let destination = directory.appendingPathComponent(safeName)

        var data: Data
        var mime = "application/octet-stream"

        switch format {
        case "pdf":
            data = try await makePDF(content: content, title: title ?? Self.titleFrom(name), options: options)
            mime = "application/pdf"

        case "docx":
            data = DocxWriter.build(markdown: content, title: title ?? Self.titleFrom(name))
            mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

        case "xlsx":
            data = try XlsxWriter.build(from: content, title: title ?? Self.titleFrom(name), options: options)
            mime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

        case "pptx":
            data = try PptxWriter.build(markdown: content, title: title ?? Self.titleFrom(name))
            mime = "application/vnd.openxmlformats-officedocument.presentationml.presentation"

        case "csv":
            data = Data(content.utf8)
            mime = "text/csv"

        case "json":
            data = Data(content.utf8)
            mime = "application/json"

        case "md", "markdown":
            data = Data(content.utf8)
            mime = "text/markdown"

        case "html":
            data = Data(HtmlDocument.wrap(body: content, title: title ?? Self.titleFrom(name)).utf8)
            mime = "text/html"

        case "txt":
            data = Data(content.utf8)
            mime = "text/plain"

        case "zip":
            data = try ZIPWriter.archive(files: Self.parseFileBundle(content))
            mime = "application/zip"

        case "swift", "py", "js", "ts", "sh", "yml", "yaml", "kt", "go":
            data = Data(content.utf8)
            mime = "text/plain"

        default:
            data = Data(content.utf8)
            mime = "text/plain"
        }

        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destination.path
        )

        let artifact = GeneratedArtifact(
            fileName: safeName,
            mimeType: mime,
            relativePath: safeName,
            byteCount: Int64(data.count),
            createdAt: Date(),
            preview: String(content.prefix(280))
        )
        recentArtifacts.append(artifact)
        if recentArtifacts.count > 60 { recentArtifacts.removeFirst(recentArtifacts.count - 60) }

        return artifact
    }

    /// Multi-file project (code repositories, app scaffolds).
    func generateProject(
        name: String,
        files: [(path: String, content: String)],
        asArchive: Bool = true
    ) throws -> GeneratedArtifact {
        guard let directory = SharedConstants.artifactURL else { throw FileFactoryError.noVault }
        let safeName = Self.sanitise(name)

        if asArchive {
            let fileName = safeName.hasSuffix(".zip") ? safeName : safeName + ".zip"
            let data = try ZIPWriter.archive(files: files)
            let url = directory.appendingPathComponent(fileName)
            try data.write(to: url, options: .atomic)
            let artifact = GeneratedArtifact(
                fileName: fileName, mimeType: "application/zip", relativePath: fileName,
                byteCount: Int64(data.count), createdAt: Date(),
                preview: files.map(\.path).prefix(20).joined(separator: "\n")
            )
            recentArtifacts.append(artifact)
            return artifact
        }

        // Unpacked folder inside the vault.
        let folder = directory.appendingPathComponent(safeName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files {
            let target = folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try file.content.write(to: target, atomically: true, encoding: .utf8)
        }
        let artifact = GeneratedArtifact(
            fileName: safeName + "/", mimeType: "inode/directory", relativePath: safeName,
            byteCount: 0, createdAt: Date(),
            preview: files.map(\.path).prefix(20).joined(separator: "\n")
        )
        recentArtifacts.append(artifact)
        return artifact
    }

    // MARK: - Options

    struct Options: Sendable {
        var theme: DocumentTheme = .luxury
        var pageSize: PageSize = .a4
        var includePageNumbers = true
        var accentHex: UInt32 = 0xC9A227
        var orientation: Orientation = .portrait

        enum DocumentTheme: String, Sendable {
            case luxury, minimal, technical, report
        }
        enum PageSize: String, Sendable {
            case a4, letter
            var size: CGSize { self == .a4 ? CGSize(width: 595, height: 842) : CGSize(width: 612, height: 792) }
        }
        enum Orientation: String, Sendable { case portrait, landscape }
    }

    // MARK: - PDF

    private func makePDF(content: String, title: String, options: Options) async throws -> Data {
        // Server-side WeasyPrint produces typographically richer output.
        if await settings.preferSelfHostedBackend, await selfHosted.isConfigured {
            if let data = try? await selfHosted.renderPDF(markdown: content, title: title) {
                if data.count > 800, data.prefix(4) == Data("%PDF".utf8) { return data }
            }
        }
        return PDFDocumentRenderer.render(markdown: content, title: title, options: options)
    }

    // MARK: - Helpers

    static func resolveName(_ raw: String, _ format: String?) -> (String, String) {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "ApexAgent-\(Int(Date().timeIntervalSince1970))" }

        let ext = (name as NSString).pathExtension.lowercased()
        if let format, !format.isEmpty {
            let normalised = format.lowercased().replacingOccurrences(of: ".", with: "")
            if ext.isEmpty {
                name += "." + (normalised == "markdown" ? "md" : normalised)
                return (name, normalised == "markdown" ? "md" : normalised)
            }
            return (name, ext)
        }
        return (name, ext.isEmpty ? "txt" : ext)
    }

    static func sanitise(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\u{0}")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "-")
        return cleaned.isEmpty ? "artifact-\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    static func titleFrom(_ fileName: String) -> String {
        (fileName as NSString).deletingPathExtension
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
    }

    /// Parses a `<<<FILE: path>>> … <<<END>>>` bundle — the wire format the
    /// model uses to emit multi-file projects in one call.
    static func parseFileBundle(_ content: String) -> [(path: String, content: String)] {
        let pattern = #"<<<FILE:\s*([^>]+?)>>>([\s\S]*?)<<<END>>>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [("README.md", content)]
        }
        let ns = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [("README.md", content)] }

        return matches.compactMap { match in
            let path = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            var body = ns.substring(with: match.range(at: 2))
            if body.hasPrefix("\n") { body.removeFirst() }
            return (path, body)
        }
    }
}

enum FileFactoryError: LocalizedError {
    case noVault
    case renderFailed(String)
    case invalidTable(String)

    var errorDescription: String? {
        switch self {
        case .noVault:
            return "The Files vault is unavailable. Check App Group \(SharedConstants.appGroupID) is enabled for the app target."
        case .renderFailed(let detail):
            return "Could not render the document: \(detail)"
        case .invalidTable(let detail):
            return "Spreadsheet content is not parseable: \(detail)"
        }
    }
}
