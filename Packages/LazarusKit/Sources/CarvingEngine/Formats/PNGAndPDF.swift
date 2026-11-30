import Foundation
import LazarusCore

/// PNG: walks the chunks (length, type, data, CRC) from IHDR to IEND and checks each CRC.
struct PNGCarver: FormatCarver {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    static let maxSize: UInt64 = 256 << 20

    func matches(_ b: UnsafeRawBufferPointer) -> Bool { b.has(Self.signature) }

    func carve(at start: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(reader.size, start + Self.maxSize)
        var pos = start + 8
        var chunks = 0
        var badCRCs = 0

        while pos + 12 <= limit {
            guard let length = try reader.u32(pos, bigEndian: true), length <= 0x7FFF_FFFF else { break }
            let type = try reader.bytes(at: pos + 4, count: 4)
            guard type.count == 4, type.allSatisfy({ (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }) else { break }
            if chunks == 0 && (type != Data("IHDR".utf8) || length != 13) { return nil }
            let end = pos + 12 + UInt64(length)
            guard end <= limit else { break }

            let body = try reader.bytes(at: pos + 4, count: 4 + Int(length))
            if CRC32.checksum(body) != (try reader.u32(pos + 8 + UInt64(length), bigEndian: true)) { badCRCs += 1 }
            chunks += 1
            pos = end
            if type == Data("IEND".utf8) {
                return badCRCs == 0
                    ? CarveResult(format: "png", length: pos - start, confidence: .high)
                    : CarveResult(format: "png", length: pos - start, confidence: .medium,
                                  note: "\(badCRCs) part(s) of the image fail their checksum, so it may be partly corrupted.")
            }
        }
        guard chunks > 0 else { return nil }
        return CarveResult(format: "png", length: pos - start, confidence: .low,
                           note: "The end of the image is missing, so it's probably cut off.")
    }
}

/// PDF: from "%PDF-1.x" to the last "%%EOF" of its incremental updates.
struct PDFCarver: FormatCarver {
    static let searchLimit: UInt64 = 256 << 20
    static let eof = Array("%%EOF".utf8)

    func matches(_ b: UnsafeRawBufferPointer) -> Bool {
        b.has(Array("%PDF-".utf8)) && b.count > 7 && (b[5] == 0x31 || b[5] == 0x32) && b[6] == 0x2E
    }

    func carve(at start: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(reader.size, start + Self.searchLimit)
        // Real PDFs have objects right after the header; random bytes after "%PDF-1.x" don't.
        let head = try reader.bytes(at: start, count: 4096)
        guard head.range(of: Data(" obj".utf8)) != nil || head.range(of: Data("\nobj".utf8)) != nil
                || head.range(of: Data("<<".utf8)) != nil
        else { return nil }

        var searchFrom = start + 8
        var lastEnd: UInt64?
        while let found = try reader.find(Self.eof, from: searchFrom, limit: limit) {
            var end = found + 5
            // Include the end-of-line after %%EOF.
            if try reader.u8(end) == 0x0D { end += 1 }
            if try reader.u8(end) == 0x0A { end += 1 }
            lastEnd = end
            // An incremental update follows if more PDF syntax comes right after.
            let next = try reader.bytes(at: end, count: 1024)
            let continues = ["xref", " obj", "trailer", "startxref"].contains { next.range(of: Data($0.utf8)) != nil }
            guard continues else { break }
            searchFrom = end
        }
        if let lastEnd {
            return CarveResult(format: "pdf", length: lastEnd - start, confidence: .high)
        }
        return CarveResult(format: "pdf", length: try truncatedLength(reader, start: start, limit: min(limit, start + (16 << 20))),
                           confidence: .low, note: "The end of the document is missing, so it's probably cut off.")
    }

    /// For a PDF with no %%EOF, ends at the first all-zero 4 KiB block (usually free space).
    private func truncatedLength(_ reader: CarveReader, start: UInt64, limit: UInt64) throws -> UInt64 {
        var o = start
        while o < limit {
            let block = try reader.bytes(at: o, count: 4096)
            if block.isEmpty || block.allSatisfy({ $0 == 0 }) { break }
            o += UInt64(block.count)
        }
        return max(o, start + 1) - start
    }
}
