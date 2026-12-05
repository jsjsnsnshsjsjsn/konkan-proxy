//
//  PptxWriter.swift
//  ApexAgent
//
//  Builds a PresentationML deck from markdown: one slide per H1/H2, bullets
//  from list items, a title slide, and a luxury dark theme. Slide dimensions
//  are 16:9 (12192000 × 6858000 EMU).
//

import Foundation

enum PptxWriter {

    struct Slide {
        var title: String
        var bullets: [String]
        var body: String?
        var isTitleSlide: Bool
    }

    static func build(markdown: String, title: String) throws -> Data {
        let slides = parseSlides(markdown: markdown, title: title)
        guard !slides.isEmpty else { throw FileFactoryError.renderFailed("no slide content") }

        var parts: [(String, Data)] = []
        parts.append(("[Content_Types].xml", Data(contentTypes(slideCount: slides.count).utf8)))
        parts.append(("_rels/.rels", Data(rootRels.utf8)))
        parts.append(("ppt/presentation.xml", Data(presentation(slideCount: slides.count).utf8)))
        parts.append(("ppt/_rels/presentation.xml.rels", Data(presentationRels(slideCount: slides.count).utf8)))
        parts.append(("ppt/slideMasters/slideMaster1.xml", Data(slideMaster.utf8)))
        parts.append(("ppt/slideMasters/_rels/slideMaster1.xml.rels", Data(slideMasterRels.utf8)))
        parts.append(("ppt/slideLayouts/slideLayout1.xml", Data(slideLayout.utf8)))
        parts.append(("ppt/slideLayouts/_rels/slideLayout1.xml.rels", Data(slideLayoutRels.utf8)))
        parts.append(("ppt/theme/theme1.xml", Data(theme.utf8)))
        parts.append(("docProps/core.xml", Data(coreProps(title: title).utf8)))

        for (index, slide) in slides.enumerated() {
            parts.append(("ppt/slides/slide\(index + 1).xml", Data(slideXML(slide).utf8)))
            parts.append(("ppt/slides/_rels/slide\(index + 1).xml.rels", Data(slideRels.utf8)))
        }

        return try ZIPWriter.archive(entries: parts.map {
            ZIPWriter.Entry(path: $0.0, data: $0.1, compress: true)
        })
    }

    // MARK: - Parsing

    static func parseSlides(markdown: String, title: String) -> [Slide] {
        let blocks = MarkdownParser.parse(markdown)
        var slides: [Slide] = [Slide(title: title.isEmpty ? "ApexAgent" : title,
                                      bullets: [],
                                      body: "Generated with ApexAgent",
                                      isTitleSlide: true)]

        var current: Slide?

        func commit() {
            guard let slide = current else { return }
            if !slide.bullets.isEmpty || slide.body != nil {
                slides.append(slide)
            }
            current = nil
        }

        for block in blocks {
            switch block {
            case .heading(let level, let text) where level <= 2:
                commit()
                current = Slide(title: MarkdownParser.plain(text), bullets: [], body: nil, isTitleSlide: false)

            case .heading(_, let text):
                if current == nil {
                    current = Slide(title: MarkdownParser.plain(text), bullets: [], body: nil, isTitleSlide: false)
                } else {
                    current?.body = (current?.body ?? "") + "\n**\(MarkdownParser.plain(text))**"
                }

            case .bulletList(let items), .orderedList(let items):
                if current == nil {
                    current = Slide(title: "Overview", bullets: [], body: nil, isTitleSlide: false)
                }
                current?.bullets.append(contentsOf: items.map(MarkdownParser.plain))

            case .paragraph(let text):
                if current == nil {
                    current = Slide(title: "Overview", bullets: [], body: nil, isTitleSlide: false)
                }
                let plain = MarkdownParser.plain(text)
                current?.body = (current?.body ?? "") + (current?.body == nil ? "" : "\n") + plain

            case .table(let headers, let rows):
                if current == nil {
                    current = Slide(title: "Data", bullets: [], body: nil, isTitleSlide: false)
                }
                let header = headers.joined(separator: " · ")
                let lines = rows.prefix(8).map { $0.joined(separator: " · ") }
                current?.bullets.append("■ " + header)
                current?.bullets.append(contentsOf: lines)

            case .quote(let text):
                if current == nil {
                    current = Slide(title: "Note", bullets: [], body: nil, isTitleSlide: false)
                }
                current?.body = (current?.body ?? "") + "\n“\(MarkdownParser.plain(text))”"

            case .codeBlock(_, let code):
                if current == nil {
                    current = Slide(title: "Code", bullets: [], body: nil, isTitleSlide: false)
                }
                current?.body = (current?.body ?? "") + "\n" + String(code.prefix(700))

            case .rule, .image:
                continue
            }
        }
        commit()

        // A deck of only the cover slide is not useful: fold content into it.
        if slides.count == 1, let cover = slides.first, !cover.bullets.isEmpty {
            return slides
        }
        return slides
    }

    // MARK: - Slide XML

    private static func slideXML(_ slide: Slide) -> String {
        if slide.isTitleSlide {
            return """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
              <p:cSld>
                <p:bg><p:bgPr><a:solidFill><a:srgbClr val="0B0D10"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>
                <p:spTree>
                  <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
                  <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
                  <p:sp>
                    <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
                    <p:spPr><a:xfrm><a:off x="838200" y="2387600"/><a:ext cx="10515600" cy="1600200"/></a:xfrm></p:spPr>
                    <p:txBody>
                      <a:bodyPr anchor="ctr" wrap="square"/>
                      <a:lstStyle/>
                      <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="4600" b="1" dirty="0"><a:solidFill><a:srgbClr val="F5F6F7"/></a:solidFill><a:latin typeface="Segoe UI Semibold"/></a:rPr><a:t>\(escape(slide.title))</a:t></a:r></a:p>
                    </p:txBody>
                  </p:sp>
                  <p:sp>
                    <p:nvSpPr><p:cNvPr id="3" name="Subtitle"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
                    <p:spPr><a:xfrm><a:off x="838200" y="4114800"/><a:ext cx="10515600" cy="900000"/></a:xfrm></p:spPr>
                    <p:txBody>
                      <a:bodyPr anchor="t" wrap="square"/>
                      <a:lstStyle/>
                      <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="1800" dirty="0"><a:solidFill><a:srgbClr val="C9A227"/></a:solidFill><a:latin typeface="Segoe UI"/></a:rPr><a:t>\(escape(slide.body ?? ""))</a:t></a:r></a:p>
                    </p:txBody>
                  </p:sp>
                  <p:sp>
                    <p:nvSpPr><p:cNvPr id="4" name="Accent"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
                    <p:spPr><a:xfrm><a:off x="838200" y="2082800"/><a:ext cx="640080" cy="45720"/></a:xfrm>
                      <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
                      <a:solidFill><a:srgbClr val="C9A227"/></a:solidFill>
                    </p:spPr>
                    <p:txBody><a:bodyPr/><a:lstStyle/><a:p/></p:txBody>
                  </p:sp>
                </p:spTree>
              </p:cSld>
              <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
            </p:sld>
            """
        }

        var paragraphs = ""

        // Title
        paragraphs += """
        <p:sp>
          <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
          <p:spPr><a:xfrm><a:off x="838200" y="457200"/><a:ext cx="10515600" cy="1143000"/></a:xfrm></p:spPr>
          <p:txBody>
            <a:bodyPr anchor="t" wrap="square"/>
            <a:lstStyle/>
            <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="3200" b="1" dirty="0"><a:solidFill><a:srgbClr val="F5F6F7"/></a:solidFill><a:latin typeface="Segoe UI Semibold"/></a:rPr><a:t>\(escape(slide.title))</a:t></a:r></a:p>
          </p:txBody>
        </p:sp>
        """

        // Content: bullets first, then body prose as paragraphs.
        var bodyParagraphs = ""
        for bullet in slide.bullets.prefix(9) {
            bodyParagraphs += """
            <a:p><a:pPr marL="285750" indent="-285750"><a:buFont typeface="Arial"/><a:buChar char="•"/></a:pPr>\
            <a:r><a:rPr lang="en-US" sz="1600" dirty="0"><a:solidFill><a:srgbClr val="D7DBE0"/></a:solidFill><a:latin typeface="Segoe UI"/></a:rPr><a:t>\(escape(bullet))</a:t></a:r></a:p>
            """
        }
        if let body = slide.body, !body.isEmpty {
            for line in body.components(separatedBy: "\n").prefix(7) where !line.isEmpty {
                let size = line.hasPrefix("**") ? 1700 : 1400
                bodyParagraphs += """
                <a:p><a:r><a:rPr lang="en-US" sz="\(size)" dirty="0"><a:solidFill><a:srgbClr val="AEB6C0"/></a:solidFill><a:latin typeface="Consolas"/></a:rPr><a:t>\(escape(MarkdownParser.plain(line)))</a:t></a:r></a:p>
                """
            }
        }
        if bodyParagraphs.isEmpty {
            bodyParagraphs = "<a:p><a:endParaRPr lang=\"en-US\"/></a:p>"
        }

        paragraphs += """
        <p:sp>
          <p:nvSpPr><p:cNvPr id="3" name="Content"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
          <p:spPr><a:xfrm><a:off x="838200" y="1828800"/><a:ext cx="10515600" cy="4206240"/></a:xfrm></p:spPr>
          <p:txBody>
            <a:bodyPr anchor="t" wrap="square"><a:normAutofit/></a:bodyPr>
            <a:lstStyle/>
            \(bodyParagraphs)
          </p:txBody>
        </p:sp>
        <p:sp>
          <p:nvSpPr><p:cNvPr id="4" name="Accent"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
          <p:spPr><a:xfrm><a:off x="838200" y="1630680"/><a:ext cx="548640" cy="38100"/></a:xfrm>
            <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
            <a:solidFill><a:srgbClr val="C9A227"/></a:solidFill>
          </p:spPr>
          <p:txBody><a:bodyPr/><a:lstStyle/><a:p/></p:txBody>
        </p:sp>
        """

        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:cSld>
            <p:bg><p:bgPr><a:solidFill><a:srgbClr val="0B0D10"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
              \(paragraphs)
            </p:spTree>
          </p:cSld>
          <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
        </p:sld>
        """
    }

    // MARK: - Package

    private static func contentTypes(slideCount: Int) -> String {
        var overrides = """
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          <Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>
          <Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>
          <Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
        """
        for index in 1...max(1, slideCount) {
            overrides += "\n  <Override PartName=\"/ppt/slides/slide\(index).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
        \(overrides)
        </Types>
        """
    }

    private static let rootRels = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
      <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
    </Relationships>
    """

    private static func presentation(slideCount: Int) -> String {
        var ids = ""
        for index in 1...max(1, slideCount) {
            ids += "\n    <p:sldId id=\"\(255 + index)\" r:id=\"rId\(index + 1)\"/>"
        }
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>
          <p:sldIdLst>\(ids)
          </p:sldIdLst>
          <p:sldSz cx="12192000" cy="6858000"/>
          <p:notesSz cx="6858000" cy="9144000"/>
        </p:presentation>
        """
    }

    private static func presentationRels(slideCount: Int) -> String {
        var rels = """
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="slideMasters/slideMaster1.xml"/>
        """
        for index in 1...max(1, slideCount) {
            rels += "\n  <Relationship Id=\"rId\(index + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(index).xml\"/>"
        }
        rels += "\n  <Relationship Id=\"rId\(slideCount + 2)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme\" Target=\"theme/theme1.xml\"/>"
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \(rels)
        </Relationships>
        """
    }

    private static let slideMaster = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <p:sldMaster xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
    xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
    xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <p:cSld>
        <p:bg><p:bgPr><a:solidFill><a:srgbClr val="0B0D10"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>
        <p:spTree>
          <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
          <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
        </p:spTree>
      </p:cSld>
      <p:clrMap bg1="dk1" tx1="lt1" bg2="dk2" tx2="lt2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>
      <p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst>
      <p:txStyles>
        <p:titleStyle><a:lvl1pPr><a:defRPr sz="3200" b="1"><a:solidFill><a:srgbClr val="F5F6F7"/></a:solidFill></a:defRPr></a:lvl1pPr></p:titleStyle>
        <p:bodyStyle><a:lvl1pPr><a:defRPr sz="1600"><a:solidFill><a:srgbClr val="D7DBE0"/></a:solidFill></a:defRPr></a:lvl1pPr></p:bodyStyle>
        <p:otherStyle><a:lvl1pPr><a:defRPr sz="1600"><a:solidFill><a:srgbClr val="D7DBE0"/></a:solidFill></a:defRPr></a:lvl1pPr></p:otherStyle>
      </p:txStyles>
    </p:sldMaster>
    """

    private static let slideMasterRels = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
      <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="../theme/theme1.xml"/>
    </Relationships>
    """

    private static let slideLayout = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <p:sldLayout xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
    xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
    xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" type="blank" preserve="1">
      <p:cSld name="Blank">
        <p:spTree>
          <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
          <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
        </p:spTree>
      </p:cSld>
      <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
    </p:sldLayout>
    """

    private static let slideLayoutRels = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="../slideMasters/slideMaster1.xml"/>
    </Relationships>
    """

    private static let slideRels = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
    </Relationships>
    """

    private static let theme = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Apex Luxury">
      <a:themeElements>
        <a:clrScheme name="Apex">
          <a:dk1><a:srgbClr val="000000"/></a:dk1>
          <a:lt1><a:srgbClr val="FFFFFF"/></a:lt1>
          <a:dk2><a:srgbClr val="0B0D10"/></a:dk2>
          <a:lt2><a:srgbClr val="F5F6F7"/></a:lt2>
          <a:accent1><a:srgbClr val="C9A227"/></a:accent1>
          <a:accent2><a:srgbClr val="35D2C0"/></a:accent2>
          <a:accent3><a:srgbClr val="8E7BFF"/></a:accent3>
          <a:accent4><a:srgbClr val="FFB454"/></a:accent4>
          <a:accent5><a:srgbClr val="4ADE80"/></a:accent5>
          <a:accent6><a:srgbClr val="FF6B6B"/></a:accent6>
          <a:hlink><a:srgbClr val="7AB8FF"/></a:hlink>
          <a:folHlink><a:srgbClr val="B69CFF"/></a:folHlink>
        </a:clrScheme>
        <a:fontScheme name="Apex">
          <a:majorFont><a:latin typeface="Segoe UI Semibold"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont>
          <a:minorFont><a:latin typeface="Segoe UI"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont>
        </a:fontScheme>
        <a:fmtScheme name="Apex">
          <a:fillStyleLst>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
          </a:fillStyleLst>
          <a:lnStyleLst>
            <a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
            <a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
            <a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
          </a:lnStyleLst>
          <a:effectStyleLst>
            <a:effectStyle><a:effectLst/></a:effectStyle>
            <a:effectStyle><a:effectLst/></a:effectStyle>
            <a:effectStyle><a:effectLst/></a:effectStyle>
          </a:effectStyleLst>
          <a:bgFillStyleLst>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
            <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
          </a:bgFillStyleLst>
        </a:fmtScheme>
      </a:themeElements>
    </a:theme>
    """

    private static func coreProps(title: String) -> String {
        let iso = ISO8601DateFormatter().string(from: Date())
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" \
        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
          <dc:title>\(escape(title))</dc:title>
          <dc:creator>ApexAgent</dc:creator>
          <dcterms:created xsi:type="dcterms:W3CDTF">\(iso)</dcterms:created>
          <dcterms:modified xsi:type="dcterms:W3CDTF">\(iso)</dcterms:modified>
        </cp:coreProperties>
        """
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
