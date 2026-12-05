//
//  AgentLogicTests.swift
//  ApexAgentTests
//
//  Tests for the pure, deterministic parts of the system: bidi isolation,
//  markdown parsing, ZIP/CRC correctness, plan decoding, cost estimation,
//  tool argument decoding and the approval risk probe.
//
//  These import the app module and therefore test the real types, not copies.
//

import XCTest
@testable import ApexAgent

final class BidiTests: XCTestCase {

    func testDetectsSoraniScript() {
        XCTAssertTrue(BidiText.containsRTLScript("سڵاو، چۆنی؟"))
        XCTAssertFalse(BidiText.containsRTLScript("Hello world"))
        XCTAssertTrue(BidiText.containsRTLScript("Use `ApexEngine` بۆ کارەکە"))
    }

    func testParagraphDirectionFollowsDominantScript() {
        XCTAssertEqual(BidiText.paragraphDirection(for: "ڕاپۆرتێک دروست بکە"), .rightToLeft)
        XCTAssertEqual(BidiText.paragraphDirection(for: "Build a report"), .leftToRight)
    }

    func testIsolationWrapsLatnTokensInsideRTL() {
        let isolated = BidiText.isolate("فایلی report.pdf لە https://example.com/x دانەبەزێنە")
        XCTAssertTrue(isolated.contains(BidiText.leftToRightIsolate))
        XCTAssertTrue(isolated.contains(BidiText.popDirectionalIsolate))
        XCTAssertTrue(isolated.contains("https://example.com/x"))
    }

    func testIsolationIsNoOpForPureEnglish() {
        let text = "Open https://example.com and run `swift build`"
        XCTAssertEqual(BidiText.isolate(text), text)
    }

    func testComposerDirectionFlipsWhileTyping() {
        XCTAssertEqual(BidiText.composerDirection(draft: "", preferred: .rightToLeft), .rightToLeft)
        XCTAssertEqual(BidiText.composerDirection(draft: "hello", preferred: .rightToLeft), .leftToRight)
        XCTAssertEqual(BidiText.composerDirection(draft: "سڵاو", preferred: .leftToRight), .rightToLeft)
    }
}

final class MarkdownParserTests: XCTestCase {

    func testParsesHeadingsParagraphsAndLists() {
        let blocks = MarkdownParser.parse("""
        # Title

        First paragraph with **bold** text.

        - one
        - two

        1. first
        2. second
        """)

        XCTAssertEqual(blocks.count, 4)
        if case .heading(let level, let text) = blocks[0] {
            XCTAssertEqual(level, 1)
            XCTAssertEqual(text, "Title")
        } else { XCTFail("expected heading") }

        if case .bulletList(let items) = blocks[2] {
            XCTAssertEqual(items, ["one", "two"])
        } else { XCTFail("expected bullet list") }

        if case .orderedList(let items) = blocks[3] {
            XCTAssertEqual(items, ["first", "second"])
        } else { XCTFail("expected ordered list") }
    }

    func testParsesFencedCodeWithLanguage() {
        let blocks = MarkdownParser.parse("""
        ```swift
        let answer = 42
        ```
        """)
        guard case .codeBlock(let language, let code) = blocks.first else {
            return XCTFail("expected code block")
        }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code, "let answer = 42")
    }

    func testParsesTable() {
        let blocks = MarkdownParser.parse("""
        | Region | Revenue |
        |---|---|
        | Erbil | 1240000 |
        | Baghdad | 2010000 |
        """)
        guard case .table(let headers, let rows) = blocks.first else {
            return XCTFail("expected table")
        }
        XCTAssertEqual(headers, ["Region", "Revenue"])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], ["Erbil", "1240000"])
    }

    func testInlineRunsPreserveEmphasis() {
        let runs = MarkdownParser.inlineRuns("plain **bold** and `code`")
        XCTAssertEqual(runs.count, 5)
        XCTAssertTrue(runs[1].isBold)
        XCTAssertTrue(runs[3].isCode)
    }

    func testPlainStripsMarkup() {
        XCTAssertEqual(MarkdownParser.plain("**bold** and `code` and [link](https://x.y)"),
                       "bold and code and link")
    }
}

final class ZIPTests: XCTestCase {

    func testArchiveHasValidSignatures() throws {
        let data = try ZIPWriter.archive(files: [
            ("README.md", "# Hello"),
            ("Sources/App.swift", "import SwiftUI")
        ])

        // Local file header signature.
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
        // End of central directory signature.
        XCTAssertTrue(Array(data.suffix(22).prefix(4)) == [0x50, 0x4B, 0x05, 0x06])
        XCTAssertGreaterThan(data.count, 100)
    }

    func testCRC32KnownVector() {
        // CRC-32 of "123456789" is 0xCBF43926.
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testUTF8EntryNamesArePreserved() throws {
        // Structural check without external deps: every entry name appears in the
        // central directory as a UTF-8 byte run.
        let data = try ZIPWriter.archive(files: [("نموونە/report.md", "سڵاو")])
        let haystack = [UInt8](data)
        let needle = [UInt8]("report.md".utf8)
        func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
            guard !needle.isEmpty, haystack.count >= needle.count else { return false }
            for start in 0...(haystack.count - needle.count)
            where Array(haystack[start..<(start + needle.count)]) == needle { return true }
            return false
        }
        XCTAssertTrue(contains(haystack, needle))
    }
}

final class PlanDecoderTests: XCTestCase {

    func testDecodesStrictJSON() {
        let json = """
        {"title":"Market research","risk":"safe","estimated_iterations":5,
         "steps":[{"summary":"Search the web","tool":"web_search_deep"},
                  {"summary":"Write the report","tool":"create_file"}]}
        """
        let plan = PlanDecoder.decode(json)
        XCTAssertEqual(plan?.steps.count, 2)
        XCTAssertEqual(plan?.riskLevel, .safe)
        XCTAssertEqual(plan?.estimatedIterations, 5)
    }

    func testExtractsJSONFromProseAndFences() {
        let text = """
        Here is the plan you asked for:
        ```json
        {"title":"Build","risk":"elevated","steps":[{"summary":"Inspect repo","tool":"github_ipa_factory"}]}
        ```
        Let me know if you want changes.
        """
        let plan = PlanDecoder.decode(text)
        XCTAssertEqual(plan?.title, "Build")
        XCTAssertEqual(plan?.steps.first?.expectedTool, "github_ipa_factory")
    }

    func testRejectsGarbage() {
        XCTAssertNil(PlanDecoder.decode("I cannot produce a plan."))
    }

    func testEmptyStepsRejected() {
        XCTAssertNil(PlanDecoder.decode(#"{"title":"x","steps":[]}"#))
    }
}

final class CostEstimatorTests: XCTestCase {

    func testBatchEstimateScalesWithMedia() {
        let small = CostEstimator.estimate(images: 3, videos: 0, averageVideoSeconds: 0,
                                           files: 0, averageFilePages: 0,
                                           model: "gemini-2.5-flash")
        let large = CostEstimator.estimate(images: 30, videos: 15, averageVideoSeconds: 60,
                                           files: 10, averageFilePages: 20,
                                           model: "gemini-2.5-flash")
        XCTAssertGreaterThan(large.inputTokens, small.inputTokens)
        XCTAssertGreaterThan(large.highUSD, small.highUSD)
        XCTAssertFalse(large.notes.isEmpty)
    }

    func testPricingKnownModels() {
        XCTAssertEqual(ModelPricing.forModel("claude-haiku-4-5").inputPerMillion, 1.0)
        XCTAssertEqual(ModelPricing.forModel("gemini-2.5-flash").outputPerMillion, 2.5)
        XCTAssertGreaterThan(ModelPricing.forModel("claude-opus-4-1").inputPerMillion,
                             ModelPricing.forModel("claude-haiku-4-5").inputPerMillion)
    }

    func testTokenEstimatorAccountsForRTL() {
        let english = TokenEstimator.text(String(repeating: "a", count: 100))
        let kurdish = TokenEstimator.text(String(repeating: "س", count: 100))
        XCTAssertGreaterThan(kurdish, english, "Kurdish tokenises denser than English")
    }

    func testEstimatorIsMonotonicInIterations() {
        let base = CostEstimator.estimate(images: 5, videos: 1, averageVideoSeconds: 30,
                                          files: 1, averageFilePages: 5,
                                          model: "claude-sonnet-4-5", iterations: 3)
        let longer = CostEstimator.estimate(images: 5, videos: 1, averageVideoSeconds: 30,
                                            files: 1, averageFilePages: 5,
                                            model: "claude-sonnet-4-5", iterations: 12)
        XCTAssertGreaterThan(longer.highUSD, base.highUSD)
    }
}

final class ToolArgumentTests: XCTestCase {

    private func call(_ json: String) -> ToolCall {
        ToolCall(name: "test", argumentsJSON: json)
    }

    func testStringAndNumberCoercion() {
        let c = call(#"{"query":"erbil","limit":5,"enabled":"true","ids":["a","b"]}"#)
        XCTAssertEqual(ToolArgs.string(c, "query"), "erbil")
        XCTAssertEqual(ToolArgs.int(c, "limit", default: 0), 5)
        XCTAssertTrue(ToolArgs.bool(c, "enabled", default: false))
        XCTAssertEqual(ToolArgs.stringArray(c, "ids"), ["a", "b"])
    }

    func testMissingKeysFallBack() {
        let c = call("{}")
        XCTAssertNil(ToolArgs.string(c, "query"))
        XCTAssertEqual(ToolArgs.int(c, "max", default: 7), 7)
        XCTAssertEqual(ToolArgs.stringArray(c, "ids"), [])
    }

    func testInvalidJSONYieldsEmptyDictionary() {
        let c = call("not json at all")
        XCTAssertTrue(c.argumentsDictionary.isEmpty)
    }
}

final class ApprovalRiskTests: XCTestCase {

    func testReadOnlySearchNeverNeedsApproval() {
        let tool = WebSearchTool(secrets: KeychainManager.shared, settings: AppSettings.shared)
        let request = tool.approvalRequest(for: ToolCall(name: "web_search_deep",
                                                         argumentsJSON: #"{"query":"swift 6"}"#))
        XCTAssertNil(request)
    }

    func testPushingToMainBranchIsDestructive() {
        let tool = GitHubTool(service: GitHubIPAService(), settings: AppSettings.shared)
        let request = tool.approvalRequest(for: ToolCall(name: "github_ipa_factory", argumentsJSON: """
        {"action":"commit_files","repo":"app","branch":"main","message":"x",
         "files":[{"path":"a.swift","content":"//"}]}
        """))
        XCTAssertEqual(request?.risk, .destructive)
    }

    func testCommitToFeatureBranchIsExternalNotDestructive() {
        let tool = GitHubTool(service: GitHubIPAService(), settings: AppSettings.shared)
        let request = tool.approvalRequest(for: ToolCall(name: "github_ipa_factory", argumentsJSON: """
        {"action":"commit_files","repo":"app","branch":"feature/x","message":"x",
         "files":[{"path":"a.swift","content":"//"}]}
        """))
        XCTAssertEqual(request?.risk, .external)
    }

    func testBrowserFormSubmitRequiresApproval() {
        let tool = BrowserTool(service: BrowserAutomationService(settings: AppSettings.shared))
        let request = tool.approvalRequest(for: ToolCall(name: "browser_automate", argumentsJSON: """
        {"purpose":"Submit the contact form","submit":true,
         "start_url":"https://example.com/contact"}
        """))
        XCTAssertEqual(request?.risk, .external)
        XCTAssertTrue(request?.summary.contains("contact form") ?? false)
    }

    func testPlainNavigationRunsUnattended() {
        let tool = BrowserTool(service: BrowserAutomationService(settings: AppSettings.shared))
        let request = tool.approvalRequest(for: ToolCall(name: "browser_automate", argumentsJSON: """
        {"purpose":"Read the docs","start_url":"https://example.com/docs"}
        """))
        XCTAssertNil(request)
    }

    func testCreatingARepoRequiresApproval() {
        let tool = GitHubTool(service: GitHubIPAService(), settings: AppSettings.shared)
        let request = tool.approvalRequest(for: ToolCall(name: "github_ipa_factory", argumentsJSON: """
        {"action":"create_repo","repo":"new-app","private":true}
        """))
        XCTAssertEqual(request?.risk, .external)
    }
}

final class AttachmentLimitTests: XCTestCase {

    private func make(_ kind: SharedMediaKind, count: Int) -> [ConversationAttachment] {
        (0..<count).map { index in
            ConversationAttachment(
                displayName: "\(kind.rawValue)-\(index)",
                kind: kind,
                contentType: "application/octet-stream",
                byteCount: 1_024,
                fileURL: URL(fileURLWithPath: "/tmp/\(kind.rawValue)-\(index)")
            )
        }
    }

    func testLimitsAreEnforcedPerKind() {
        let attachments = make(.image, count: 40) + make(.video, count: 20) + make(.file, count: 14)
        let limited = attachments.respectingLimits()

        XCTAssertEqual(limited.imageCount, SharedConstants.maxImages)
        XCTAssertEqual(limited.videoCount, SharedConstants.maxVideos)
        XCTAssertEqual(limited.fileCount, SharedConstants.maxFiles)
        XCTAssertEqual(limited.count, 55)
    }

    func testProductLimitsAreExactly30_15_10() {
        XCTAssertEqual(SharedConstants.maxImages, 30)
        XCTAssertEqual(SharedConstants.maxVideos, 15)
        XCTAssertEqual(SharedConstants.maxFiles, 10)
    }
}

final class FileFactoryNamingTests: XCTestCase {

    func testInfersFormatFromExtension() {
        let (name, format) = FileFactory.resolveName("Quarterly Report.pdf", nil)
        XCTAssertEqual(name, "Quarterly Report.pdf")
        XCTAssertEqual(format, "pdf")
    }

    func testAddsExtensionFromExplicitFormat() {
        let (name, format) = FileFactory.resolveName("summary", "markdown")
        XCTAssertEqual(name, "summary.md")
        XCTAssertEqual(format, "md")
    }

    func testSanitisesPathSeparators() {
        XCTAssertEqual(FileFactory.sanitise("../../etc/passwd"), "..-..-etc-passwd")
        XCTAssertEqual(FileFactory.sanitise("report:2026?.pdf"), "report-2026-.pdf")
    }

    func testParsesMultiFileBundle() {
        let content = """
        <<<FILE: Sources/App.swift>>>
        import SwiftUI
        <<<END>>>
        <<<FILE: README.md>>>
        # Demo
        <<<END>>>
        """
        let files = FileFactory.parseFileBundle(content)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0].path, "Sources/App.swift")
        XCTAssertEqual(files[1].content.trimmingCharacters(in: .whitespacesAndNewlines), "# Demo")
    }
}

final class XlsxParsingTests: XCTestCase {

    func testParsesMarkdownTablesIntoSheets() {
        let markdown = """
        ### Sheet: Revenue
        | Region | Revenue |
        |---|---|
        | Erbil | 1240000 |
        | Baghdad | 2010000 |
        """
        let sheets = XlsxWriter.parseSheets(from: markdown)
        XCTAssertEqual(sheets.count, 1)
        XCTAssertEqual(sheets[0].name, "Revenue")
        XCTAssertEqual(sheets[0].headers, ["Region", "Revenue"])
        XCTAssertEqual(sheets[0].rows.count, 2)
    }

    func testParsesCSVBlocks() {
        let sheets = XlsxWriter.parseSheets(from: "region,revenue\nErbil,1240000\nBaghdad,2010000")
        XCTAssertEqual(sheets.first?.headers, ["region", "revenue"])
        XCTAssertEqual(sheets.first?.rows.count, 2)
    }

    func testSheetNamesAreExcelSafe() {
        let sheets = XlsxWriter.parseSheets(from: """
        ### Sheet: Q1/Q2 [draft]: *
        | A | B |
        |---|---|
        | 1 | 2 |
        """)
        XCTAssertFalse(sheets[0].name.contains("/"))
        XCTAssertFalse(sheets[0].name.contains("["))
        XCTAssertLessThanOrEqual(sheets[0].name.count, 31)
    }

    func testPptxSlidesSplitOnHeadings() {
        let slides = PptxWriter.parseSlides(markdown: """
        ## Overview
        First slide body.

        ## Numbers
        - revenue up 12%
        - churn down 3%
        """, title: "Deck")
        XCTAssertEqual(slides.count, 3)          // cover + 2 content slides
        XCTAssertTrue(slides[0].isTitleSlide)
        XCTAssertEqual(slides[2].title, "Numbers")
        XCTAssertEqual(slides[2].bullets.count, 2)
    }
}

final class MemoryTests: XCTestCase {

    func testHashedVectorIsStableAndNormalised() {
        let a = EmbeddingBag.vector(for: "user prefers Kurdish replies")
        let b = EmbeddingBag.vector(for: "user prefers Kurdish replies")
        XCTAssertEqual(a, b)

        let norm = sqrt(a.reduce(0) { $0 + $1 * $1 })
        XCTAssertEqual(norm, 1.0, accuracy: 0.001)
    }

    func testSimilarTextScoresHigherThanUnrelatedText() {
        let query = EmbeddingBag.vector(for: "deploy fastapi backend to cloud run")
        let related = EmbeddingBag.vector(for: "the backend is a fastapi service deployed on cloud run")
        let unrelated = EmbeddingBag.vector(for: "my favourite colour is olive green")

        XCTAssertGreaterThan(EmbeddingBag.cosine(query, related),
                             EmbeddingBag.cosine(query, unrelated))
    }

    func testDistillationExtractsPreferences() {
        let candidates = MemoryStore.extractCandidates(
            from: "I prefer answers in Kurdish. The project is a SwiftUI app called ApexAgent. Nice weather today."
        )
        XCTAssertTrue(candidates.contains { $0.kind == .preference })
        XCTAssertTrue(candidates.contains { $0.kind == .fact })
    }

    func testSecretDetection() {
        XCTAssertTrue(MemoryTool.looksSecret("the key is sk-abcdefghijklmnopqrstuvwx"))
        XCTAssertTrue(MemoryTool.looksSecret("ghp_abcdefghijklmnopqrstuvwxyz1234"))
        XCTAssertFalse(MemoryTool.looksSecret("I prefer Kurdish responses"))
    }
}

final class GitWorkflowTemplateTests: XCTestCase {

    func testTemplateIsValidWorkflow() {
        let contents = IPAWorkflowTemplate.contents
        XCTAssertTrue(contents.contains("workflow_dispatch"))
        XCTAssertTrue(contents.contains("CODE_SIGNING_ALLOWED=NO"))
        XCTAssertTrue(contents.contains("ApexAgent-unsigned-ipa"))
        XCTAssertFalse(contents.contains("TODO"))
    }

    func testApexPrimaryAccentMatchesTheme() {
        // Guard against the accent drifting between assets and code.
        XCTAssertEqual(Theme.Palette.brass, Color(hex: 0xC9A227, alpha: 1.0))
    }
}
