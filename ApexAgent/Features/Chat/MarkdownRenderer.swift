//
//  MarkdownRenderer.swift
//  ApexAgent
//
//  Renders assistant messages with correct bidirectional behaviour:
//
//    • The paragraph direction follows the message's dominant script.
//    • Code blocks, tables and inline code are FORCED LTR with
//      `layoutDirection(.leftToRight)` — a fenced Swift block inside a Kurdish
//      message must never mirror.
//    • Long URLs and identifiers are isolated so trailing punctuation stays put.
//    • Streaming text renders progressively without re-laying out the whole
//      transcript (blocks are value types keyed by index).
//

import SwiftUI

struct MarkdownRenderer: View {

    let markdown: String
    var isStreaming: Bool = false
    /// Shown when the message contains media references.
    var baseFont: Font = Theme.Typography.body

    private var blocks: [MDBlock] { MarkdownParser.parse(markdown) }

    var body: some View {
        VStack(alignment: BidiText.horizontalAlignment(for: markdown), spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
            if isStreaming {
                StreamingCursor()
            }
        }
        .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: markdown))
    }

    // MARK: - Blocks

    @ViewBuilder
    private func blockView(_ block: MDBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(inline(text))
                .font(headingFont(level))
                .foregroundStyle(Theme.Palette.textPrimary)
                .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: text))
                .padding(.top, level == 1 ? 8 : 4)

        case .paragraph(let text):
            Text(inline(text))
                .font(baseFont)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: text))
                .textSelection(.enabled)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle()
                            .fill(Theme.Palette.brass.opacity(0.85))
                            .frame(width: 5, height: 5)
                            .offset(y: -3)
                        Text(inline(item))
                            .font(baseFont)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: item))
                    }
                }
            }
            .padding(.leading, 2)

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text("\(index + 1).")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.Palette.brass)
                        Text(inline(item))
                            .font(baseFont)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: item))
                    }
                }
            }

        case .codeBlock(let language, let code):
            CodePanel(code: code, language: language)

        case .quote(let text):
            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.Palette.brass.opacity(0.7))
                    .frame(width: 3)
                Text(inline(text))
                    .font(Theme.Typography.callout)
                    .italic()
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, alignment: BidiText.frameAlignment(for: text))
            }
            .padding(.vertical, 2)

        case .table(let headers, let rows):
            MarkdownTable(headers: headers, rows: rows)

        case .rule:
            Rectangle()
                .fill(Theme.Palette.hairline)
                .frame(height: 1)
                .padding(.vertical, 6)

        case .image(let alt, _):
            Label(alt.isEmpty ? "Image" : alt, systemImage: "photo")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 22, weight: .bold, design: .rounded)
        case 2: return .system(size: 19, weight: .semibold, design: .rounded)
        default: return .system(size: 16.5, weight: .semibold)
        }
    }

    /// Inline markdown → AttributedString, with LTR isolation for identifiers
    /// inside RTL prose.
    private func inline(_ text: String) -> AttributedString {
        let isolated = BidiText.isolate(text)
        guard var attributed = try? AttributedString(
            markdown: isolated,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return AttributedString(isolated)
        }
        // Collect ranges first: mutating an AttributedString invalidates the
        // Runs view that produced them.
        let codeRanges = attributed.runs
            .filter { $0.inlinePresentationIntent?.contains(.code) == true }
            .map(\.range)
        for range in codeRanges {
            attributed[range].font = .system(size: 13.5, design: .monospaced)
            attributed[range].foregroundColor = Theme.Palette.teal
        }

        let linkRanges = attributed.runs.filter { $0.link != nil }.map(\.range)
        for range in linkRanges {
            attributed[range].foregroundColor = Color(hex: 0x7AB8FF)
            attributed[range].underlineStyle = .single
        }
        return attributed
    }
}

// MARK: - Code panel

struct CodePanel: View {

    let code: String
    var language: String?

    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 5) {
                    ForEach([Color(hex: 0xFF6B6B), Color(hex: 0xFFB454), Color(hex: 0x4ADE80)], id: \.self) { color in
                        Circle().fill(color.opacity(0.75)).frame(width: 7, height: 7)
                    }
                    if let language, !language.isEmpty {
                        Text(language.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .padding(.leading, 4)
                    }
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    Haptics.success()
                    withAnimation(Theme.Motion.snappy) { didCopy = true }
                    Task {
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        withAnimation(Theme.Motion.snappy) { didCopy = false }
                    }
                } label: {
                    Label(didCopy ? "Copied" : "Copy",
                          systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(didCopy ? Theme.Palette.success : Theme.Palette.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().overlay(Theme.Palette.hairline)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(Theme.Typography.mono)
                    .foregroundStyle(Color(hex: 0xD7E0EA))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Code always reads left-to-right, even inside an RTL message.
        .environment(\.layoutDirection, .leftToRight)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(hex: 0x0A0C0F))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
        )
    }
}

// MARK: - Table

struct MarkdownTable: View {

    let headers: [String]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        Text(header)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.brassSoft)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .frame(minWidth: 96, alignment: .leading)
                    }
                }
                .background(Theme.Palette.brass.opacity(0.10))

                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(spacing: 0) {
                        ForEach(0..<headers.count, id: \.self) { column in
                            Text(column < row.count ? row[column] : "")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .frame(minWidth: 96, alignment: .leading)
                        }
                    }
                    .background(index.isMultiple(of: 2) ? Color.white.opacity(0.02) : .clear)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.Palette.hairline, lineWidth: 1)
        )
    }
}

// MARK: - Streaming cursor

struct StreamingCursor: View {

    @State private var visible = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(Theme.Palette.brass)
            .frame(width: 7, height: 15)
            .opacity(visible ? 1 : 0.15)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    visible = false
                }
            }
    }
}
