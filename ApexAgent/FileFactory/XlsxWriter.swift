//
//  XlsxWriter.swift
//  ApexAgent
//
//  Real SpreadsheetML: shared strings, typed numeric cells, formulas that Excel
//  and Numbers both evaluate, frozen header row, auto-filter, column widths,
//  header styling and zebra striping.
//
//  Accepted markdown input (any mix):
//    • GFM tables (one sheet per table)
//    • CSV blocks
//    • `### Sheet: Name` headings to name the following table
//    • numbers and `=SUM(A1:A9)` formulas passthrough
//

import Foundation

enum XlsxWriter {

    struct Sheet {
        var name: String
        var headers: [String]
        var rows: [[String]]
    }

    static func build(from content: String, title: String, options: FileFactory.Options) throws -> Data {
        let sheets = parseSheets(from: content)
        guard !sheets.isEmpty else {
            throw FileFactoryError.invalidTable("no table or CSV block found")
        }

        var parts: [(String, Data)] = []
        parts.append(("[Content_Types].xml", Data(contentTypes(sheetCount: sheets.count).utf8)))
        parts.append(("_rels/.rels", Data(rootRels.utf8)))
        parts.append(("xl/workbook.xml", Data(workbook(sheets: sheets).utf8)))
        parts.append(("xl/_rels/workbook.xml.rels", Data(workbookRels(sheetCount: sheets.count).utf8)))
        parts.append(("xl/styles.xml", Data(styles.utf8)))

        // Shared strings table.
        var shared: [String] = []
        var sharedIndex: [String: Int] = [:]
        func intern(_ value: String) -> Int {
            if let index = sharedIndex[value] { return index }
            let index = shared.count
            shared.append(value)
            sharedIndex[value] = index
            return index
        }

        for (index, sheet) in sheets.enumerated() {
            let xml = worksheet(sheet: sheet, intern: intern)
            parts.append(("xl/worksheets/sheet\(index + 1).xml", Data(xml.utf8)))
        }

        parts.append(("xl/sharedStrings.xml", Data(sharedStrings(shared).utf8)))
        parts.append(("docProps/core.xml", Data(coreProps(title: title).utf8)))
        parts.append(("docProps/app.xml", Data(appProps.utf8)))

        return try ZIPWriter.archive(entries: parts.map {
            ZIPWriter.Entry(path: $0.0, data: $0.1, compress: true)
        })
    }

    // MARK: - Parsing

    static func parseSheets(from content: String) -> [Sheet] {
        var sheets: [Sheet] = []
        var pendingName: String? = nil
        var csvBuffer: [String] = []

        func flushCSV() {
            guard !csvBuffer.isEmpty else { return }
            let rows = csvBuffer.map { line -> [String] in
                line.components(separatedBy: line.contains("\t") ? "\t" : ",")
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
            }
            if let headers = rows.first, rows.count > 1 {
                sheets.append(Sheet(name: pendingName ?? "Sheet\(sheets.count + 1)",
                                    headers: headers,
                                    rows: Array(rows.dropFirst())))
            }
            csvBuffer.removeAll()
        }

        let lines = content.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Sheet naming convention.
            if trimmed.lowercased().hasPrefix("### sheet") || trimmed.lowercased().hasPrefix("## sheet") {
                flushCSV()
                let name = trimmed.replacingOccurrences(of: "#", with: "")
                    .replacingOccurrences(of: "sheet", with: "", options: .caseInsensitive)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                pendingName = name.isEmpty ? nil : name
                index += 1
                continue
            }

            // Table start.
            if trimmed.contains("|"), index + 1 < lines.count,
               lines[index + 1].contains("-") {
                flushCSV()
                let headers = MarkdownParser.splitRow(trimmed).map(MarkdownParser.plain)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].contains("|"),
                      !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(MarkdownParser.splitRow(lines[index]))
                    index += 1
                }
                sheets.append(Sheet(name: pendingName ?? "Sheet\(sheets.count + 1)",
                                    headers: headers, rows: rows))
                pendingName = nil
                continue
            }

            // CSV / TSV accumulation.
            if trimmed.contains(",") || trimmed.contains("\t") {
                csvBuffer.append(trimmed)
            } else {
                flushCSV()
            }
            index += 1
        }
        flushCSV()

        // Fallback: a bullet list of key/value pairs becomes a two-column sheet.
        if sheets.isEmpty {
            let items = content.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("- ") || $0.hasPrefix("• ") || $0.hasPrefix("* ") }
            if !items.isEmpty {
                let rows = items.map { item -> [String] in
                    let body = String(item.dropFirst(2))
                    if let colon = body.firstIndex(of: ":") {
                        return [String(body[body.startIndex..<colon]).trimmingCharacters(in: .whitespaces),
                                String(body[body.index(after: colon)...]).trimmingCharacters(in: .whitespaces)]
                    }
                    return [body, ""]
                }
                sheets.append(Sheet(name: "Data", headers: ["Item", "Value"], rows: rows))
            }
        }

        // Sanitise sheet names for Excel (≤ 31 chars, no []:*?/\).
        return sheets.enumerated().map { index, sheet in
            var name = sheet.name
            for character in ["[", "]", ":", "*", "?", "/", "\\"] {
                name = name.replacingOccurrences(of: character, with: "-")
            }
            if name.isEmpty { name = "Sheet\(index + 1)" }
            return Sheet(name: String(name.prefix(31)), headers: sheet.headers, rows: sheet.rows)
        }
    }

    // MARK: - Worksheet XML

    private static func worksheet(sheet: Sheet, intern: (String) -> Int) -> String {
        let columnCount = max(1, sheet.headers.count)

        func columnLetter(_ index: Int) -> String {
            var value = index
            var result = ""
            repeat {
                result = String(UnicodeScalar(UInt8(65 + value % 26))) + result
                value = value / 26 - 1
            } while value >= 0
            return result
        }

        func cell(_ value: String, column: Int, row: Int, styleIndex: Int?, formulaCapable: Bool = true) -> String {
            let reference = "\(columnLetter(column))\(row)"
            let trimmed = value.trimmingCharacters(in: .whitespaces)

            // Formula passthrough.
            if formulaCapable, trimmed.hasPrefix("="), trimmed.count > 1 {
                let formula = trimmed.dropFirst()
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                let styleAttr = styleIndex.map { " s=\"\($0)\"" } ?? ""
                return "<c r=\"\(reference)\"\(styleAttr)><f>\(formula)</f></c>"
            }

            // Numeric cells stay numeric so Excel can compute with them.
            if let number = Double(trimmed.replacingOccurrences(of: ",", with: "")),
               !trimmed.isEmpty,
               !trimmed.hasPrefix("0") || trimmed == "0" {
                let styleAttr = styleIndex.map { " s=\"\($0)\"" } ?? ""
                return "<c r=\"\(reference)\"\(styleAttr)><v>\(number)</v></c>"
            }

            if trimmed.isEmpty { return "" }
            let styleAttr = styleIndex.map { " s=\"\($0)\"" } ?? ""
            return "<c r=\"\(reference)\"\(styleAttr) t=\"s\"><v>\(intern(trimmed))</v></c>"
        }

        var rowsXML = ""
        // Header row: style index 1 (bold on dark).
        var headerCells = ""
        for (column, header) in sheet.headers.enumerated() {
            headerCells += cell(header.isEmpty ? " " : header, column: column, row: 1, styleIndex: 1)
        }
        rowsXML += "<row r=\"1\" ht=\"22\" customHeight=\"1\">\(headerCells)</row>"

        for (offset, row) in sheet.rows.enumerated() {
            let rowNumber = offset + 2
            var cells = ""
            for column in 0..<columnCount {
                let value = column < row.count ? row[column] : ""
                let style = offset.isMultiple(of: 2) ? 2 : nil
                cells += cell(value, column: column, row: rowNumber, styleIndex: style)
            }
            rowsXML += "<row r=\"\(rowNumber)\">\(cells)</row>"
        }

        // Column widths from the longest content per column.
        var columnsXML = ""
        for column in 0..<columnCount {
            let headerLength = sheet.headers.indices.contains(column) ? sheet.headers[column].count : 8
            let contentLength = sheet.rows.map { $0.indices.contains(column) ? $0[column].count : 0 }.max() ?? 0
            let width = min(60, max(10, max(headerLength, contentLength) + 4))
            columnsXML += "<col min=\"\(column + 1)\" max=\"\(column + 1)\" width=\"\(width)\" customWidth=\"1\"/>"
        }

        let lastRow = sheet.rows.count + 1
        let range = "A1:\(columnLetter(columnCount - 1))\(max(1, lastRow))"

        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetViews>
            <sheetView workbookViewId="0" tabSelected="1">
              <pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>
            </sheetView>
          </sheetViews>
          <sheetFormatPr defaultRowHeight="16"/>
          <cols>\(columnsXML)</cols>
          <sheetData>\(rowsXML)</sheetData>
          <autoFilter ref="\(range)"/>
          <pageMargins left="0.5" right="0.5" top="0.6" bottom="0.6" header="0.3" footer="0.3"/>
        </worksheet>
        """
    }

    // MARK: - Package parts

    private static func contentTypes(sheetCount: Int) -> String {
        var overrides = """
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
          <Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
          <Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>
        """
        for index in 1...max(1, sheetCount) {
            overrides += "\n  <Override PartName=\"/xl/worksheets/sheet\(index).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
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
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
      <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
      <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
    </Relationships>
    """

    private static func workbook(sheets: [Sheet]) -> String {
        let entries = sheets.enumerated().map { index, sheet in
            "<sheet name=\"\(escape(sheet.name))\" sheetId=\"\(index + 1)\" r:id=\"rId\(index + 1)\"/>"
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets>\(entries)</sheets>
        </workbook>
        """
    }

    private static func workbookRels(sheetCount: Int) -> String {
        var rels = ""
        for index in 1...max(1, sheetCount) {
            rels += "\n  <Relationship Id=\"rId\(index)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(index).xml\"/>"
        }
        rels += "\n  <Relationship Id=\"rId\(sheetCount + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        rels += "\n  <Relationship Id=\"rId\(sheetCount + 2)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings\" Target=\"sharedStrings.xml\"/>"
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(rels)
        </Relationships>
        """
    }

    private static func sharedStrings(_ strings: [String]) -> String {
        let items = strings.map { "<si><t xml:space=\"preserve\">\(escape($0))</t></si>" }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="\(strings.count)" uniqueCount="\(strings.count)">\(items)</sst>
        """
    }

    /// Style index 0 = default, 1 = header, 2 = zebra row.
    private static let styles = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <fonts count="3">
        <font><sz val="11"/><name val="Calibri"/><color rgb="FF1F2328"/></font>
        <font><b/><sz val="11"/><name val="Calibri"/><color rgb="FF0B0D10"/></font>
        <font><sz val="11"/><name val="Calibri"/><color rgb="FF1F2328"/></font>
      </fonts>
      <fills count="4">
        <fill><patternFill patternType="none"/></fill>
        <fill><patternFill patternType="gray125"/></fill>
        <fill><patternFill patternType="solid"><fgColor rgb="FFF4F1E6"/><bgColor indexed="64"/></patternFill></fill>
        <fill><patternFill patternType="solid"><fgColor rgb="FFFAFAF7"/><bgColor indexed="64"/></patternFill></fill>
      </fills>
      <borders count="2">
        <border><left/><right/><top/><bottom/><diagonal/></border>
        <border>
          <left style="thin"><color rgb="FFE2E2E2"/></left>
          <right style="thin"><color rgb="FFE2E2E2"/></right>
          <top style="thin"><color rgb="FFE2E2E2"/></top>
          <bottom style="thin"><color rgb="FFE2E2E2"/></bottom>
          <diagonal/>
        </border>
      </borders>
      <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
      <cellXfs count="3">
        <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
        <xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1">
          <alignment vertical="center" wrapText="1"/>
        </xf>
        <xf numFmtId="0" fontId="2" fillId="3" borderId="1" xfId="0" applyFill="1" applyBorder="1" applyAlignment="1">
          <alignment vertical="top" wrapText="1"/>
        </xf>
      </cellXfs>
      <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
    </styleSheet>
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

    private static let appProps = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
      <Application>ApexAgent</Application>
    </Properties>
    """

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
