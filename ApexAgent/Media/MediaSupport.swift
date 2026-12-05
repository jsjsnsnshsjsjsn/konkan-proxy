//
//  MediaSupport.swift
//  ApexAgent
//
//  Small, dependency-free extractors used by the batch pipeline.
//

import Foundation
import PDFKit

// MARK: - PDF text

enum PDFTextExtractor {
    static func extract(url: URL, maxPages: Int = 40) -> String {
        guard let document = PDFDocument(url: url) else { return "" }
        var output: [String] = []
        let pageCount = min(maxPages, document.pageCount)
        for index in 0..<pageCount {
            if let page = document.page(at: index), let text = page.string, !text.isEmpty {
                output.append("--- page \(index + 1) ---\n\(text)")
            }
        }
        if document.pageCount > maxPages {
            output.append("…[\(document.pageCount - maxPages) more pages omitted]")
        }
        return output.joined(separator: "\n\n")
    }
}

// MARK: - ZIP listing

/// Reads the central directory only — instant, constant memory, works on
/// multi-gigabyte archives.
enum ZIPInspector {
    static func listing(url: URL, maxEntries: Int = 400) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd(), size > 22 else { return nil }

        // Locate End Of Central Directory: scan the last 64 KB backwards.
        let tailLength = min(Int(size), 65_536)
        try? handle.seek(toOffset: size - UInt64(tailLength))
        guard let tail = try? handle.read(upToCount: tailLength), tail.count >= 22 else { return nil }

        var eocdOffset: Int?
        for index in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                eocdOffset = index
                break
            }
        }
        guard let eocd = eocdOffset else { return "ZIP archive (central directory not found in tail)" }

        func u16(_ data: Data, _ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
        }

        let entryCount = Int(u16(tail, eocd + 10))
        let directorySize = u32(tail, eocd + 12)
        let directoryOffset = u32(tail, eocd + 16)

        try? handle.seek(toOffset: UInt64(directoryOffset))
        guard let directory = try? handle.read(upToCount: Int(min(directorySize, 8 * 1024 * 1024))) else {
            return "ZIP archive with \(entryCount) entries"
        }

        var entries: [String] = []
        var cursor = 0
        while cursor + 46 <= directory.count, entries.count < maxEntries {
            guard u32(directory, cursor) == 0x0201_4B50 else { break }
            let compressed = u32(directory, cursor + 20)
            let nameLength = Int(u16(directory, cursor + 28))
            let extraLength = Int(u16(directory, cursor + 30))
            let commentLength = Int(u16(directory, cursor + 32))
            let nameStart = cursor + 46
            guard nameStart + nameLength <= directory.count else { break }
            let name = String(data: directory.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8) ?? "<binary>"
            entries.append("\(name)  (\(compressed) B)")
            cursor = nameStart + nameLength + extraLength + commentLength
        }

        var header = "ZIP archive · \(entryCount) entries"
        if entryCount > maxEntries { header += " (listing first \(maxEntries))" }
        return header + "\n" + entries.joined(separator: "\n")
    }
}

// MARK: - Compression helper

/// Thin wrapper over Apple's decompression so call sites read clearly.
enum Compression {
    static func decompress(_ data: Data, algorithm: NSData.CompressionAlgorithm = .zlib) -> Data? {
        guard !data.isEmpty else { return nil }
        return try? (data as NSData).decompressed(using: algorithm) as Data
    }

    static func compress(_ data: Data, algorithm: NSData.CompressionAlgorithm = .zlib) -> Data? {
        guard !data.isEmpty else { return nil }
        return try? (data as NSData).compressed(using: algorithm) as Data
    }
}
