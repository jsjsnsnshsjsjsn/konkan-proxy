//
//  MarkdownParser.swift
//  ApexAgent
//
//  A focused markdown → block-tree parser shared by the PDF, DOCX and PPTX
//  writers. It supports exactly the subset an LLM reliably produces: headings,
//  paragraphs, bullet/ordered lists, fenced code, block quotes, horizontal
//  rules, and GFM tables. Anything unknown degrades to a paragraph.
//

import Foundation

enum MDBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case bulletList([String])
    case orderedList([String])
    case codeBlock(language: String?, code: String)
    case quote(text: String)
    case table(headers: [String], rows: [[String]])
    case rule
    case image(alt: String, url: String)
}

enum MarkdownParser {

    static func parse(_ markdown: String) -> [MDBlock] {
        var blocks: [MDBlock] = []
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty { index += 1; continue }

            // Fenced code
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.codeBlock(language: language.isEmpty ? nil : language,
                                         code: code.joined(separator: "\n")))
                continue
            }

            // Headings
            if let heading = headingMatch(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // Rules
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.rule)
                index += 1
                continue
            }

            // Tables: a header row followed by a separator row of dashes/pipes
            if trimmed.contains("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1]) {
                let headers = splitRow(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(splitRow(lines[index]))
                    index += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // Block quote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quoteLines.append(String(lines[index].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // Lists
            if isBullet(trimmed) {
                var items: [String] = []
                while index < lines.count, isBullet(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append(stripBullet(lines[index].trimmingCharacters(in: .whitespaces)))
                    index += 1
                }
                blocks.append(.bulletList(items))
                continue
            }
            if isOrdered(trimmed) {
                var items: [String] = []
                while index < lines.count, isOrdered(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append(stripOrdered(lines[index].trimmingCharacters(in: .whitespaces)))
                    index += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            // Standalone image
            if let image = imageMatch(trimmed) {
                blocks.append(.image(alt: image.alt, url: image.url))
                index += 1
                continue
            }

            // Paragraph: consume until a blank line or a block starter
            var paragraph: [String] = []
            while index < lines.count {
                let current = lines[index].trimmingCharacters(in: .whitespaces)
                if current.isEmpty || current.hasPrefix("```") || headingMatch(current) != nil
                    || isBullet(current) || isOrdered(current) || current.hasPrefix(">")
                    || (current.contains("|") && index + 1 < lines.count && isTableSeparator(lines[index + 1])) {
                    break
                }
                paragraph.append(current)
                index += 1
            }
            if !paragraph.isEmpty {
                blocks.append(.paragraph(text: paragraph.joined(separator: " ")))
            }
        }
        return blocks
    }

    // MARK: - Inline formatting

    /// Strips inline markdown for renderers that use attributed strings.
    static func plain(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: #"!\[([^\]]*)\]\(([^)]+)\)"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\[([^\]]+)\]\(([^)]+)\)"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(\*\*|__)(.*?)\1"#, with: "$2", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(\*|_)(.*?)\1"#, with: "$2", options: .regularExpression)
        result = result.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"~~(.*?)~~"#, with: "$1", options: .regularExpression)
        return result.replacingOccurrences(of: #"\\([\\`*_{}\[\]()#+\-.!])"#, with: "$1", options: .regularExpression)
    }

    /// Splits inline text into runs, preserving bold/code emphasis for
    /// NSAttributedString-based renderers.
    struct InlineRun {
        var text: String
        var isBold: Bool
        var isCode: Bool
        var isItalic: Bool
        var link: String?
    }

    static func inlineRuns(_ text: String) -> [InlineRun] {
        var runs: [InlineRun] = []
        let pattern = #"(\*\*[^*]+\*\*|__[^_]+__|`[^`]+`|\*[^*]+\*|_[^_]+_|\[[^\]]+\]\([^)]+\))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [InlineRun(text: text, isBold: false, isCode: false, isItalic: false, link: nil)]
        }

        let ns = text as NSString
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                runs.append(InlineRun(text: ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                                      isBold: false, isCode: false, isItalic: false, link: nil))
            }
            let token = ns.substring(with: match.range)
            if token.hasPrefix("**") || token.hasPrefix("__") {
                runs.append(InlineRun(text: String(token.dropFirst(2).dropLast(2)), isBold: true, isCode: false, isItalic: false, link: nil))
            } else if token.hasPrefix("`") {
                runs.append(InlineRun(text: String(token.dropFirst().dropLast()), isBold: false, isCode: true, isItalic: false, link: nil))
            } else if token.hasPrefix("*") || token.hasPrefix("_") {
                runs.append(InlineRun(text: String(token.dropFirst().dropLast()), isBold: false, isCode: false, isItalic: true, link: nil))
            } else if token.hasPrefix("[") {
                if let close = token.range(of: "]("),
                   let end = token.range(of: ")", options: .backwards) {
                    let label = String(token[token.index(after: token.startIndex)..<close.lowerBound])
                    let url = String(token[close.upperBound..<end.lowerBound])
                    runs.append(InlineRun(text: label, isBold: false, isCode: false, isItalic: false, link: url))
                }
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            runs.append(InlineRun(text: ns.substring(from: cursor), isBold: false, isCode: false, isItalic: false, link: nil))
        }
        return runs.isEmpty ? [InlineRun(text: text, isBold: false, isCode: false, isItalic: false, link: nil)] : runs
    }

    // MARK: - Helpers

    private static func headingMatch(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        var rest = Substring(line)
        while rest.hasPrefix("#"), level < 6 {
            level += 1
            rest = rest.dropFirst()
        }
        guard level > 0, rest.hasPrefix(" ") else { return nil }
        return (level, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.contains(":") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func splitRow(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func isBullet(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ")
    }

    private static func stripBullet(_ line: String) -> String {
        String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func isOrdered(_ line: String) -> Bool {
        guard let dot = line.firstIndex(of: ".") else { return false }
        let prefix = line[line.startIndex..<dot]
        return !prefix.isEmpty && prefix.allSatisfy(\.isNumber) && line.index(after: dot) < line.endIndex
            && line[line.index(after: dot)] == " "
    }

    private static func stripOrdered(_ line: String) -> String {
        guard let dot = line.firstIndex(of: ".") else { return line }
        return String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
    }

    private static func imageMatch(_ line: String) -> (alt: String, url: String)? {
        let pattern = #"^!\[([^\]]*)\]\(([^)]+)\)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
              match.numberOfRanges >= 3 else { return nil }
        let ns = line as NSString
        return (ns.substring(with: match.range(at: 1)), ns.substring(with: match.range(at: 2)))
    }
}
