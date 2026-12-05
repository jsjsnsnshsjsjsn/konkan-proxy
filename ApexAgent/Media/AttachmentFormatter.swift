//
//  AttachmentFormatter.swift
//  ApexAgent
//
//  Turns attachments into (a) a compact manifest for the model prompt and
//  (b) inline blocks for the *small* subset that is worth sending directly.
//  Everything large is deliberately left on disk and handed to
//  `analyze_media_batch`, which owns the streaming pipeline.
//

import Foundation

enum AttachmentFormatter {

    /// Total inline payload budget across the whole turn. Above this the model
    /// gets the manifest only and must call the media tool.
    static let inlineBudgetBytes = 12 * 1024 * 1024

    // MARK: - Prompt manifest

    static func promptBlock(for attachments: [ConversationAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }

        var lines: [String] = []
        lines.append("<attachments count=\"\(attachments.count)\" images=\"\(attachments.imageCount)\" videos=\"\(attachments.videoCount)\" files=\"\(attachments.fileCount)\">")

        for attachment in attachments {
            var attributes = "id=\(attachment.id) kind=\(attachment.kind.rawValue) name=\"\(attachment.displayName)\" size=\(attachment.formattedSize)"
            if let duration = attachment.durationSeconds {
                attributes += " duration=\(String(format: "%.1f", duration))s"
            }
            if let width = attachment.pixelWidth, let height = attachment.pixelHeight {
                attributes += " dimensions=\(width)x\(height)"
            }
            lines.append("  <item \(attributes) />")
        }

        lines.append("</attachments>")
        lines.append("""
        Use `analyze_media_batch` with these ids to process videos, large files, or any batch that exceeds what is inlined. \
        Small images may already be inlined below; do not re-analyse them unnecessarily.
        """)
        return lines.joined(separator: "\n")
    }

    // MARK: - Inline blocks

    /// Images under 3.5 MB are inlined (downscaled first); PDFs under 8 MB are
    /// inlined for providers that accept them. Videos are never inlined — they
    /// always go through the File API or keyframe extraction.
    static func inlineBlocks(for attachments: [ConversationAttachment], maxInlineImages: Int) -> [MessageBlock] {
        var blocks: [MessageBlock] = []
        var budget = inlineBudgetBytes
        var imagesInlined = 0

        for attachment in attachments {
            guard budget > 0 else { break }

            switch attachment.kind {
            case .image:
                guard imagesInlined < maxInlineImages else { continue }
                if let data = ImagePipeline.downscaledJPEG(url: attachment.fileURL,
                                                           maxEdge: 1568,
                                                           quality: 0.82),
                   data.count < budget {
                    blocks.append(.image(data, mimeType: "image/jpeg"))
                    budget -= data.count
                    imagesInlined += 1
                }

            case .file:
                let mime = attachment.contentType.lowercased()
                let isPDF = mime.contains("pdf") || attachment.displayName.lowercased().hasSuffix(".pdf")
                let isText = mime.hasPrefix("text/") || ["json", "csv", "md", "yml", "yaml", "swift", "py", "js"]
                    .contains((attachment.displayName as NSString).pathExtension.lowercased())

                if isPDF, attachment.byteCount < 8 * 1024 * 1024, attachment.byteCount < Int64(budget) {
                    if let data = try? Data(contentsOf: attachment.fileURL, options: .mappedIfSafe) {
                        blocks.append(.inlineFile(data, mimeType: "application/pdf", name: attachment.displayName))
                        budget -= data.count
                    }
                } else if isText, attachment.byteCount < 400_000 {
                    if let data = try? Data(contentsOf: attachment.fileURL, options: .mappedIfSafe),
                       let text = String(data: data, encoding: .utf8) {
                        let clipped = text.count > 60_000 ? String(text.prefix(60_000)) + "\n…[truncated]" : text
                        blocks.append(.text("<file name=\"\(attachment.displayName)\">\n\(clipped)\n</file>"))
                        budget -= clipped.utf8.count
                    }
                }

            case .video:
                // Never inlined. The media tool streams it.
                continue
            }
        }

        return blocks
    }

    // MARK: - Planning summary

    static func planningSummary(for attachments: [ConversationAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        let sizes = ByteCountFormatter.string(fromByteCount: attachments.totalBytes, countStyle: .file)
        var parts = ["\(attachments.count) attachment(s) totalling \(sizes)"]
        if attachments.imageCount > 0 { parts.append("\(attachments.imageCount) image(s)") }
        if attachments.videoCount > 0 {
            let totalDuration = attachments.compactMap(\.durationSeconds).reduce(0, +)
            parts.append("\(attachments.videoCount) video(s), \(Int(totalDuration))s total")
        }
        if attachments.fileCount > 0 { parts.append("\(attachments.fileCount) document(s)") }
        return parts.joined(separator: ", ")
    }
}
