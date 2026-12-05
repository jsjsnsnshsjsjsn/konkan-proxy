//
//  ZIPWriter.swift
//  ApexAgent
//
//  Minimal, correct ZIP writer (deflate + stored fallback). Used for DOCX,
//  XLSX, PPTX and user-facing .zip archives.
//
//  Implements the parts of PKZIP/APPNOTE that matter:
//    • local file headers + data descriptors avoided (sizes known up front)
//    • central directory + End Of Central Directory
//    • CRC-32, DOS timestamps, UTF-8 name flag
//

import Foundation

enum ZIPWriter {

    struct Entry {
        var path: String
        var data: Data
        var compress: Bool
    }

    static func archive(files: [(path: String, content: String)]) throws -> Data {
        try archive(entries: files.map { Entry(path: $0.path, data: Data($0.content.utf8), compress: true) })
    }

    static func archive(files: [(path: String, data: Data)]) throws -> Data {
        try archive(entries: files.map { Entry(path: $0.path, data: $0.data, compress: true) })
    }

    static func archive(entries: [Entry]) throws -> Data {
        var output = Data()
        var central = Data()
        let now = Date()
        let (dosTime, dosDate) = dosTimestamp(now)

        for entry in entries {
            let nameData = Data(entry.path.utf8)
            let crc = CRC32.checksum(entry.data)

            // Try deflate; keep stored when compression does not help.
            var payload = entry.data
            var method: UInt16 = 0

            if entry.compress, entry.data.count > 64,
               let compressed = Compression.compress(entry.data),
               compressed.count < entry.data.count {
                payload = compressed
                method = 8
            }

            let offset = UInt32(output.count)

            // ── Local file header ──────────────────────────────────────────
            output.append(u32: 0x0403_4B50)
            output.append(u16: 20)                 // version needed
            output.append(u16: 0x0800)             // UTF-8 flag
            output.append(u16: method)
            output.append(u16: dosTime)
            output.append(u16: dosDate)
            output.append(u32: crc)
            output.append(u32: UInt32(payload.count))
            output.append(u32: UInt32(entry.data.count))
            output.append(u16: UInt16(nameData.count))
            output.append(u16: 0)                  // extra length
            output.append(nameData)
            output.append(payload)

            // ── Central directory entry ────────────────────────────────────
            central.append(u32: 0x0201_4B50)
            central.append(u16: 20)                // version made by
            central.append(u16: 20)                // version needed
            central.append(u16: 0x0800)
            central.append(u16: method)
            central.append(u16: dosTime)
            central.append(u16: dosDate)
            central.append(u32: crc)
            central.append(u32: UInt32(payload.count))
            central.append(u32: UInt32(entry.data.count))
            central.append(u16: UInt16(nameData.count))
            central.append(u16: 0)                 // extra
            central.append(u16: 0)                 // comment
            central.append(u16: 0)                 // disk number
            central.append(u16: 0)                 // internal attrs
            central.append(u32: 0)                 // external attrs
            central.append(u32: offset)
            central.append(nameData)
        }

        let centralOffset = UInt32(output.count)
        output.append(central)

        // ── End of central directory ───────────────────────────────────────
        output.append(u32: 0x0605_4B50)
        output.append(u16: 0)                      // disk
        output.append(u16: 0)                      // disk with CD
        output.append(u16: UInt16(entries.count))
        output.append(u16: UInt16(entries.count))
        output.append(u32: UInt32(central.count))
        output.append(u32: centralOffset)
        output.append(u16: 0)                      // comment length

        return output
    }

    // MARK: - DOS timestamp

    private static func dosTimestamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, (components.year ?? 2024) - 1980)
        let month = components.month ?? 1
        let day = components.day ?? 1
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = (components.second ?? 0) / 2

        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

// MARK: - CRC32

enum CRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) == 1 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
            }
            return value
        }
    }()

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - Little-endian appends

extension Data {
    mutating func append(u16 value: UInt16) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    mutating func append(u32 value: UInt32) {
        append(contentsOf: [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ])
    }
}
