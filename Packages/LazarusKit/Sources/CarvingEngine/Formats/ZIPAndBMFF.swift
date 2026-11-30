import Foundation
import LazarusCore

/// ZIP and ZIP-based formats (DOCX, XLSX, PPTX): local file headers → central directory → end of
/// central directory record. The entry names identify Office Open XML documents.
struct ZIPCarver: FormatCarver {
    static let maxSize: UInt64 = 4 << 30
    static let local: UInt32 = 0x0403_4B50, central: UInt32 = 0x0201_4B50, eocd: UInt32 = 0x0605_4B50
    static let zip64EOCD: UInt32 = 0x0606_4B50, zip64Locator: UInt32 = 0x0706_4B50, descriptor: UInt32 = 0x0807_4B50

    func matches(_ b: UnsafeRawBufferPointer) -> Bool { b.has([0x50, 0x4B, 0x03, 0x04]) }

    func carve(at start: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(reader.size, start + Self.maxSize)
        var pos = start
        var entries = 0
        var names: [String] = []
        var centralEntries = 0

        // Local file headers.
        while pos + 30 <= limit, try reader.u32(pos, bigEndian: false) == Self.local {
            guard let flags = try reader.u16(pos + 6, bigEndian: false),
                  let method = try reader.u16(pos + 8, bigEndian: false),
                  var csize = (try reader.u32(pos + 18, bigEndian: false)).map(UInt64.init),
                  let nameLen = try reader.u16(pos + 26, bigEndian: false),
                  let extraLen = try reader.u16(pos + 28, bigEndian: false),
                  nameLen > 0, nameLen <= 1024,
                  [0, 8, 9, 12, 14, 93, 95, 98, 99].contains(method)
            else { break }
            let nameBytes = try reader.bytes(at: pos + 30, count: Int(nameLen))
            guard nameBytes.count == Int(nameLen), !nameBytes.contains(where: { $0 < 0x20 }) else { break }
            let dataStart = pos + 30 + UInt64(nameLen) + UInt64(extraLen)

            if csize == 0xFFFF_FFFF {  // ZIP64: real size in the 0x0001 extra field
                csize = try zip64CompressedSize(reader, extra: pos + 30 + UInt64(nameLen), length: UInt64(extraLen)) ?? csize
            }
            var next: UInt64
            if flags & 0x08 != 0 && csize == 0 {
                // Sizes come after the data, in a data descriptor; find the next header instead.
                guard let found = try nextHeader(reader, from: dataStart, limit: limit) else { break }
                next = found
            } else {
                next = dataStart + csize
                if flags & 0x08 != 0, try reader.u32(next, bigEndian: false) == Self.descriptor { next += 16 }
                else if flags & 0x08 != 0 { next += 12 }
            }
            guard next <= limit else { break }
            entries += 1
            if names.count < 256 { names.append(String(decoding: nameBytes, as: UTF8.self)) }
            pos = next
        }
        guard entries > 0 else { return nil }

        // Central directory, then (ZIP64) end records, then the classic EOCD.
        while pos + 46 <= limit, try reader.u32(pos, bigEndian: false) == Self.central {
            guard let n = try reader.u16(pos + 28, bigEndian: false),
                  let x = try reader.u16(pos + 30, bigEndian: false),
                  let c = try reader.u16(pos + 32, bigEndian: false)
            else { break }
            pos += 46 + UInt64(n) + UInt64(x) + UInt64(c)
            centralEntries += 1
        }
        if try reader.u32(pos, bigEndian: false) == Self.zip64EOCD, let size = try reader.u64(pos + 4, bigEndian: false) {
            pos += 12 + size
        }
        if try reader.u32(pos, bigEndian: false) == Self.zip64Locator { pos += 20 }

        let format = Self.subtype(names)
        if try reader.u32(pos, bigEndian: false) == Self.eocd,
           let commentLen = try reader.u16(pos + 20, bigEndian: false) {
            let end = pos + 22 + UInt64(commentLen)
            if end <= limit, centralEntries > 0 {
                return CarveResult(format: format, length: end - start, confidence: centralEntries == entries ? .high : .medium)
            }
        }
        return CarveResult(format: format, length: pos - start, confidence: .low,
                           note: "The archive's index is missing, so it's probably cut off. Some contents may still be recoverable with a repair tool.")
    }

    static func subtype(_ names: [String]) -> String {
        guard names.contains("[Content_Types].xml") else { return "zip" }
        if names.contains(where: { $0.hasPrefix("word/") }) { return "docx" }
        if names.contains(where: { $0.hasPrefix("xl/") }) { return "xlsx" }
        if names.contains(where: { $0.hasPrefix("ppt/") }) { return "pptx" }
        return "zip"
    }

    private func zip64CompressedSize(_ reader: CarveReader, extra: UInt64, length: UInt64) throws -> UInt64? {
        var o = extra
        while o + 4 <= extra + length {
            guard let id = try reader.u16(o, bigEndian: false), let size = try reader.u16(o + 2, bigEndian: false) else { return nil }
            if id == 0x0001, size >= 16 { return try reader.u64(o + 12, bigEndian: false) }
            o += 4 + UInt64(size)
        }
        return nil
    }

    private func nextHeader(_ reader: CarveReader, from: UInt64, limit: UInt64) throws -> UInt64? {
        var o = from
        while let found = try reader.find([0x50, 0x4B], from: o, limit: limit) {
            switch try reader.u32(found, bigEndian: false) {
            case Self.descriptor: return found + 16
            case Self.local, Self.central: return found
            default: o = found + 1
            }
        }
        return nil
    }
}

/// ISO Base Media File Format: MP4, MOV, HEIC/HEIF, CR3. Walks the top-level boxes from `ftyp`.
struct BMFFCarver: FormatCarver {
    static let maxSize: UInt64 = 64 << 30
    static let topLevel: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "uuid", "meta", "pdin",
                                        "moof", "mfra", "styp", "sidx", "ssix", "prft", "emsg", "pnot", "junk"]

    func matches(_ b: UnsafeRawBufferPointer) -> Bool {
        guard b.has(Array("ftyp".utf8), at: 4), b.count >= 12 else { return false }
        let size = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        return size >= 16 && size <= 512 && size % 4 == 0 && (8..<12).allSatisfy { b[$0].isPrintableASCII }
    }

    func carve(at start: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(reader.size, start + Self.maxSize)
        guard let ftypSize = try reader.u32(start, bigEndian: true) else { return nil }
        let ftyp = try reader.bytes(at: start + 8, count: Int(ftypSize) - 8)
        guard ftyp.count >= 8 else { return nil }
        let major = String(decoding: ftyp.prefix(4), as: UTF8.self)
        let compatible = stride(from: 8, to: ftyp.count - 3, by: 4).map {
            String(decoding: ftyp[ftyp.startIndex + $0..<ftyp.startIndex + $0 + 4], as: UTF8.self)
        }

        var pos = start
        var seen = Set<String>()
        var truncated = false
        while pos + 8 <= limit {
            guard let size32 = try reader.u32(pos, bigEndian: true) else { break }
            let typeBytes = try reader.bytes(at: pos + 4, count: 4)
            guard typeBytes.count == 4, typeBytes.allSatisfy(\.isPrintableASCII) else { break }
            let type = String(decoding: typeBytes, as: UTF8.self)
            guard Self.topLevel.contains(type) else { break }
            var size = UInt64(size32)
            if size32 == 1 {
                guard let large = try reader.u64(pos + 8, bigEndian: true), large >= 16 else { break }
                size = large
            } else if size32 == 0 {
                // "Extends to end of file": the true end is unknown.
                seen.insert(type)
                truncated = true
                pos = limit
                break
            }
            guard size >= 8 else { break }
            seen.insert(type)
            if pos + size > limit {
                truncated = true
                pos = limit
                break
            }
            pos += size
        }

        let format = Self.format(major: major, compatible: compatible)
        let complete: Bool = switch format {
        case "heic": seen.contains("meta")
        default: seen.contains("moov") && seen.contains("mdat")
        }
        guard pos > start + UInt64(ftypSize) || complete else { return nil }  // just an ftyp box: not useful

        if !truncated && complete {
            return CarveResult(format: format, length: pos - start, confidence: .high)
        }
        let missingIndex = (format != "heic" && !seen.contains("moov"))
        return CarveResult(format: format, length: pos - start, confidence: .low,
                           note: missingIndex ? "The file's index (moov) is missing, so it may not play without repair."
                                              : "The end of the file is missing, so it's probably cut off.")
    }

    static func format(major: String, compatible: [String]) -> String {
        let brands = [major] + compatible
        if major == "qt  " { return "mov" }
        if major == "crx " { return "cr3" }
        if brands.contains(where: { ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "avif"].contains($0) }) {
            return "heic"
        }
        if major == "M4V " || major == "M4VH" || major == "M4VP" { return "m4v" }
        return "mp4"
    }
}
