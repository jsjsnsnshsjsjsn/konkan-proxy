//
//  FileFactoryTool.swift
//  ApexAgent
//
//  `create_file` — the deliverable machine. Every document the user can
//  download is produced here and surfaced as a rich card in chat + the vault.
//

import Foundation

struct FileFactoryTool: AgentTool {

    let name = "create_file"
    let risk: ToolRisk = .write
    let isConcurrencySafe = true

    private let factory: FileFactory
    private let settings: AppSettings

    init(factory: FileFactory, settings: AppSettings) {
        self.factory = factory
        self.settings = settings
    }

    let description = """
    Generates a real, downloadable file from content you write. This is how you deliver work — \
    never dump a whole document into the chat.

    Formats: pdf, docx, xlsx, pptx, csv, json, md, html, txt, zip, and source files (swift/py/js/ts/sh/yml).

    Content rules:
    • `pdf` / `docx` / `pptx`: full markdown (headings, lists, tables, fenced code). Write substantial, complete documents.
    • `xlsx`: markdown tables, CSV blocks, or `### Sheet: Name` sections. Numbers stay numeric and `=SUM(...)` formulas work.
    • `pptx`: one slide per `## Heading`.
    • `zip` or a code repo: use the bundle format for every file:
        <<<FILE: path/to/file.swift>>>
        …content…
        <<<END>>>
    • Reference the produced file by name in your reply; it appears as a card automatically.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "file_name": {"type": "string", "description": "Including extension, e.g. 'Market-Analysis.pdf'. Extension decides the format."},
        "format": {"type": "string", "enum": ["pdf", "docx", "xlsx", "pptx", "csv", "json", "md", "html", "txt", "zip", "swift", "py", "js", "ts", "sh", "yml"], "description": "Optional override when the name has no extension."},
        "content": {"type": "string", "description": "Full file content (markdown for documents, bundle format for multi-file archives)."},
        "title": {"type": "string", "description": "Document title for PDF/DOCX/PPTX cover pages."},
        "theme": {"type": "string", "enum": ["luxury", "minimal", "technical", "report"], "description": "PDF visual theme. Default luxury."},
        "is_project": {"type": "boolean", "description": "Set true when content is a multi-file bundle so the result is a proper source tree."}
      },
      "required": ["file_name", "content"]
    }
    """

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? { nil }

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let fileName = ToolArgs.string(call, "file_name")
            ?? ToolArgs.string(call, "filename")
            ?? ToolArgs.string(call, "name")
            ?? ""
        guard !fileName.isEmpty else {
            return .failure("Missing file_name", hint: "Include the extension, e.g. `report.pdf`.")
        }
        let content = ToolArgs.string(call, "content") ?? ""
        guard !content.isEmpty else {
            return .failure("Missing content", hint: "Provide the complete file body.")
        }

        let format = ToolArgs.string(call, "format")
        let title = ToolArgs.string(call, "title")
        let themeName = ToolArgs.string(call, "theme") ?? "luxury"
        let isProject = ToolArgs.bool(call, "is_project", default: false)

        context.progress("Generating \(fileName)")

        do {
            let artifact: FileFactory.GeneratedArtifact
            let bundleFiles = FileFactory.parseFileBundle(content)
            if isProject || bundleFiles.count > 1 {
                // Multi-file bundle: always a proper project tree/archive.
                artifact = try await factory.generateProject(name: fileName, files: bundleFiles, asArchive: true)
            } else if format == "zip" {
                if bundleFiles.count > 1 {
                    artifact = try await factory.generateProject(name: fileName, files: bundleFiles, asArchive: true)
                } else {
                    artifact = try await factory.generate(
                        fileName: fileName, format: format, content: content, title: title,
                        options: FileFactory.Options(theme: FileFactory.Options.DocumentTheme(rawValue: themeName) ?? .luxury)
                    )
                }
            } else {
                artifact = try await factory.generate(
                    fileName: fileName,
                    format: format,
                    content: content,
                    title: title,
                    options: FileFactory.Options(theme: FileFactory.Options.DocumentTheme(rawValue: themeName) ?? .luxury)
                )
            }

            let size = ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .file)
            return ToolResult(
                content: """
                CREATED: \(artifact.fileName) (\(size), \(artifact.mimeType))
                Shown to the user as a downloadable card in chat and saved to the Files vault.
                Reference it in your final answer by name.
                """,
                artifacts: [ToolArtifact(
                    fileName: artifact.fileName,
                    mimeType: artifact.mimeType,
                    localURL: artifact.absoluteURL,
                    byteCount: artifact.byteCount,
                    kind: ArtifactKind.infer(from: artifact.fileName, mimeType: artifact.mimeType)
                )],
                displaySummary: "\(artifact.fileName) · \(size)"
            )
        } catch {
            return .failure(error.localizedDescription,
                            hint: "Check the format and try again; for spreadsheets include a markdown table or CSV block.")
        }
    }
}
