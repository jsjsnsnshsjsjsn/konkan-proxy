//
//  BidiText.swift
//  ApexAgent
//
//  Bidirectional text engine.
//
//  Sorani Kurdish (ckb) is RTL. LLM output mixes Kurdish prose with LTR
//  identifiers, URLs, code blocks and English filenames. Rendering that raw
//  produces "bidi soup": a trailing parenthesis jumps to the wrong side, a
//  path gets reversed, a code block melts.
//
//  Two layers solve it:
//   1. `BidiText.isolate(_:)` wraps LTR runs in Unicode isolates (U+2066 FSI /
//      U+2069 PDI) so the paragraph direction never leaks into them.
//   2. `RichMarkdown` splits the message into blocks and forces `.LTR` base
//      direction on code blocks and tables (see MarkdownRenderer.swift).
//

import Foundation
import SwiftUI

enum BidiText {

    // MARK: - Unicode controls

    static let firstStrongIsolate = "\u{2066}"   // FSI
    static let leftToRightIsolate = "\u{2067}"   // LRI
    static let rightToLeftIsolate = "\u{2068}"   // RLI
    static let popDirectionalIsolate = "\u{2069}" // PDI
    static let leftToRightMark = "\u{200E}"      // LRM
    static let rightToLeftMark = "\u{200F}"      // RLM

    // MARK: - Script detection

    /// Sorani/Arabic script block (Arabic, Arabic Supplement, Extended-A,
    /// Arabic Presentation Forms). Kurdish Sorani lives here.
    static func containsRTLScript(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0600...0x06FF,   // Arabic
                 0x0750...0x077F,   // Arabic Supplement
                 0x08A0...0x08FF,   // Arabic Extended-A
                 0xFB50...0xFDFF,   // Presentation Forms-A
                 0xFE70...0xFEFF:   // Presentation Forms-B
                return true
            default:
                return false
            }
        }
    }

    static func isRTL(languageCode: String) -> Bool {
        ["ckb", "ar", "fa", "he", "ur", "ku"].contains(languageCode.lowercased())
    }

    /// Paragraph direction for a whole message: a single strong RTL character
    /// is enough to flip it.
    static func paragraphDirection(for text: String) -> LayoutDirection {
        containsRTLScript(text) ? .rightToLeft : .leftToRight
    }

    static func alignment(for text: String) -> TextAlignment {
        containsRTLScript(text) ? .trailing : .leading
    }

    static func frameAlignment(for text: String) -> Alignment {
        containsRTLScript(text) ? .trailing : .leading
    }

    /// `VStack`/`HStack` take a `HorizontalAlignment`, not a full `Alignment`.
    static func horizontalAlignment(for text: String) -> HorizontalAlignment {
        containsRTLScript(text) ? .trailing : .leading
    }

    // MARK: - Isolation

    /// Wraps every run of LTR-significant tokens (URLs, paths, versions,
    /// identifiers, e-mail addresses, snake_case names) in an isolate.
    /// Only applied when the surrounding paragraph is RTL — in LTR text this
    /// is a no-op and costs nothing.
    static func isolate(_ text: String) -> String {
        guard containsRTLScript(text) else { return text }
        return isolateTokens(in: text)
    }

    private static let tokenRegex: NSRegularExpression = {
        // URLs / emails / paths with slashes / dotted identifiers / snake_case
        // / versions / hex colours / inline `code` spans.
        let pattern = """
        (`[^`\\n]+`)\
        |(https?://[^\\s)\\]]+)\
        |(mailto:[^\\s)\\]]+)\
        |([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,})\
        |((?:~|/)[A-Za-z0-9._~/-]{2,})\
        |(\\b[A-Za-z_][A-Za-z0-9_]*(?:\\.[A-Za-z_][A-Za-z0-9_]*)+\\b)\
        |(\\b[A-Za-z]+_[A-Za-z0-9_]+\\b)\
        |(\\bv?\\d+\\.\\d+(?:\\.\\d+)*\\b)
        """
        // Pattern is authored by us and validated at build time by the app
        // tests; force-try is safe here.
        return try! NSRegularExpression(pattern: pattern, options: [.useUnicodeWordBoundaries])
    }()

    private static func isolateTokens(in text: String) -> String {
        let ns = text as NSString
        let matches = tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let token = ns.substring(with: match.range)
            output += leftToRightIsolate + token + popDirectionalIsolate
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    /// Sanitises a filename or tool result for display inside RTL prose
    /// without altering the actual string used on disk.
    static func displayPath(_ path: String) -> String {
        guard containsRTLScript(path) == false else { return path }
        return leftToRightIsolate + path + popDirectionalIsolate
    }

    /// Direction of the composer: follows the user's chosen UI language, but
    /// flips live while typing the other script. Feels native in both modes.
    static func composerDirection(draft: String, preferred: LayoutDirection) -> LayoutDirection {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return preferred }
        return containsRTLScript(trimmed) ? .rightToLeft : .leftToRight
    }
}
