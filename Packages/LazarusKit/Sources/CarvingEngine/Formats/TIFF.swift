import Foundation
import LazarusCore

/// Walks a TIFF structure (also used for EXIF blocks and TIFF-based RAW formats) to find the
/// file's extent, vendor and capture date.
struct TIFFStructure {
    var bigEndian: Bool
    /// Bytes from the TIFF header to the end of the furthest referenced data.
    var extent: UInt64
    var make: String?
    var isDNG = false
    var hasImageData = false
    var dateTaken: Date?

    static let maxIFDs = 64
    static let maxEntries = 1024

    /// Parses the TIFF that starts at `base`. Offsets inside a TIFF are relative to `base`.
    /// Returns `nil` if the structure is invalid.
    static func parse(_ reader: CarveReader, base: UInt64, limit: UInt64) throws -> TIFFStructure? {
        guard let order = try reader.u16(base, bigEndian: true) else { return nil }
        let be: Bool
        switch order {
        case 0x4D4D: be = true   // "MM"
        case 0x4949: be = false  // "II"
        default: return nil
        }
        guard try reader.u16(base + 2, bigEndian: be) == 42,
              let first = try reader.u32(base + 4, bigEndian: be), first >= 8, UInt64(first) < limit
        else { return nil }

        var s = TIFFStructure(bigEndian: be, extent: 8)
        var queue: [UInt64] = [UInt64(first)]
        var visited = Set<UInt64>()
        var dateTimeFallback: Date?

        while let ifd = queue.first, visited.count < maxIFDs {
            queue.removeFirst()
            guard ifd >= 8, ifd < limit, visited.insert(ifd).inserted else { continue }
            guard let count = try reader.u16(base + ifd, bigEndian: be), count > 0, count <= maxEntries else {
                if visited.count == 1 { return nil }  // IFD0 must be valid
                continue
            }
            let ifdEnd = ifd + 2 + UInt64(count) * 12 + 4
            guard ifdEnd <= limit else { return visited.count == 1 ? nil : s }
            s.extent = max(s.extent, ifdEnd)

            var stripOffsets: [UInt64] = [], stripCounts: [UInt64] = []
            var tileOffsets: [UInt64] = [], tileCounts: [UInt64] = []
            var thumbOffset: UInt64?, thumbLength: UInt64?

            for e in 0..<UInt64(count) {
                let entry = base + ifd + 2 + e * 12
                guard let tag = try reader.u16(entry, bigEndian: be),
                      let type = try reader.u16(entry + 2, bigEndian: be),
                      let n = try reader.u32(entry + 4, bigEndian: be)
                else { return nil }
                guard let typeSize = Self.typeSize(type) else {
                    if visited.count == 1 && e == 0 { return nil }  // garbage, not a TIFF
                    continue
                }
                let byteCount = UInt64(typeSize) * UInt64(n)
                let valueOffset: UInt64 = byteCount <= 4 ? ifd + 2 + e * 12 + 8
                    : UInt64(try reader.u32(entry + 8, bigEndian: be) ?? 0)
                if byteCount > 4 {
                    guard valueOffset + byteCount <= limit else { continue }
                    s.extent = max(s.extent, valueOffset + byteCount)
                }

                func values() throws -> [UInt64] {
                    guard n <= 65_536 else { return [] }
                    return try (0..<UInt64(n)).compactMap { k in
                        switch type {
                        case 3: try reader.u16(base + valueOffset + k * 2, bigEndian: be).map(UInt64.init)
                        case 4, 13: try reader.u32(base + valueOffset + k * 4, bigEndian: be).map(UInt64.init)
                        default: nil
                        }
                    }
                }
                func ascii() throws -> String? {
                    let d = try reader.bytes(at: base + valueOffset, count: Int(min(byteCount, 256)))
                    return String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
                }

                switch tag {
                case 271: s.make = try ascii()
                case 273: stripOffsets = try values()
                case 279: stripCounts = try values()
                case 324: tileOffsets = try values()
                case 325: tileCounts = try values()
                case 513: thumbOffset = try values().first
                case 514: thumbLength = try values().first
                case 330: queue += try values()           // SubIFDs (RAW full-size image lives here)
                case 34665: queue += try values()         // EXIF IFD
                case 50706: s.isDNG = true
                case 36867: if s.dateTaken == nil { s.dateTaken = try ascii().flatMap(Self.exifDate) }  // DateTimeOriginal
                case 306: dateTimeFallback = try ascii().flatMap(Self.exifDate)
                default: break
                }
            }

            for (o, c) in Array(zip(stripOffsets, stripCounts)) + Array(zip(tileOffsets, tileCounts)) where c > 0 {
                s.hasImageData = true
                if o + c <= limit { s.extent = max(s.extent, o + c) }
            }
            if let o = thumbOffset, let l = thumbLength, l > 0, o + l <= limit {
                s.hasImageData = true
                s.extent = max(s.extent, o + l)
            }

            if let next = try reader.u32(base + ifd + 2 + UInt64(count) * 12, bigEndian: be), next != 0 {
                queue.append(UInt64(next))
            }
        }
        s.dateTaken = s.dateTaken ?? dateTimeFallback
        return s
    }

    static func typeSize(_ type: UInt16) -> Int? {
        switch type {
        case 1, 2, 6, 7: 1      // BYTE, ASCII, SBYTE, UNDEFINED
        case 3, 8: 2            // SHORT, SSHORT
        case 4, 9, 11, 13: 4    // LONG, SLONG, FLOAT, IFD
        case 5, 10, 12: 8       // RATIONAL, SRATIONAL, DOUBLE
        default: nil
        }
    }

    /// EXIF dates are "YYYY:MM:DD HH:MM:SS" in the camera's local time with no zone, so they're
    /// read as local time, which is how Finder and Photos show them.
    static func exifDate(_ s: String) -> Date? {
        let parts = s.split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
        guard parts.count >= 6, parts[0] > 1900, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute, c.second) = (parts[0], parts[1], parts[2], parts[3], parts[4], parts[5])
        return Calendar(identifier: .gregorian).date(from: c)
    }
}

/// TIFF-based RAW formats (CR2, NEF, ARW, DNG) and plain TIFF.
struct TIFFCarver: FormatCarver {
    static let maxSize: UInt64 = 512 << 20

    func matches(_ b: UnsafeRawBufferPointer) -> Bool {
        b.has([0x49, 0x49, 0x2A, 0x00]) || b.has([0x4D, 0x4D, 0x00, 0x2A])
    }

    func carve(at offset: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(Self.maxSize, reader.size - offset)
        guard let t = try TIFFStructure.parse(reader, base: offset, limit: limit), t.hasImageData else { return nil }

        let isCR2 = try reader.bytes(at: offset + 8, count: 4) == Data([0x43, 0x52, 0x02, 0x00])
        let make = t.make?.uppercased() ?? ""
        let format = if isCR2 { "cr2" }
            else if t.isDNG { "dng" }
            else if make.hasPrefix("NIKON") { "nef" }
            else if make.hasPrefix("SONY") { "arw" }
            else { "tiff" }
        return CarveResult(format: format, length: t.extent, confidence: .high,
                           note: format == "tiff" ? nil : "Size worked out from the file's internal structure.",
                           date: t.dateTaken)
    }
}
