import Foundation
import LazarusCore

/// JPEG/JFIF/EXIF.
///
/// Walks the marker segments, then the entropy-coded scan data, until EOI. In scan data every
/// 0xFF must be followed by 0x00 (stuffing), a restart marker, or a real marker. Anything else
/// means the file is cut off or overwritten there. A complete file needs a frame header (SOFn),
/// at least one scan (SOS) and EOI. Without SOF and SOS it isn't treated as a JPEG at all, which
/// rejects coincidental FF D8 FF bytes.
///
/// Each 4 KiB block of scan data is also checked for entropy. Compressed image data is close to
/// 8 bits/byte. A block of text, padding or zeros inside it means other data got spliced in,
/// usually because the file was fragmented and carving assumed it was contiguous.
struct JPEGCarver: FormatCarver {
    static let maxSize: UInt64 = 64 << 20
    static let entropyBlock = 4096
    static let minimumScanEntropy = 6.0

    func matches(_ b: UnsafeRawBufferPointer) -> Bool { b.has([0xFF, 0xD8, 0xFF]) }

    func carve(at start: UInt64, reader: CarveReader) throws -> CarveResult? {
        let limit = min(reader.size, start + Self.maxSize)
        var pos = start + 2
        var sawFrame = false, sawScan = false
        var date: Date?
        var suspiciousBlocks = 0

        segments: while pos + 4 <= limit {
            guard try reader.u8(pos) == 0xFF, var marker = try reader.u8(pos + 1) else { break }
            while marker == 0xFF {  // fill bytes
                pos += 1
                guard let m = try reader.u8(pos + 1) else { break segments }
                marker = m
            }
            switch marker {
            case 0xD9:  // EOI
                guard sawFrame, sawScan else { return nil }
                let length = pos + 2 - start
                return suspiciousBlocks > 0
                    ? CarveResult(format: "jpeg", length: length, confidence: .medium,
                                  note: "Parts of the image data look like other data. The file was probably fragmented, so the picture may be partly corrupted.",
                                  date: date)
                    : CarveResult(format: "jpeg", length: length, confidence: .high, date: date)
            case 0xD8, 0x00, 0x02...0xBF:
                break segments  // not valid here
            case 0x01, 0xD0...0xD7:
                pos += 2
            default:
                guard let len = try reader.u16(pos + 2, bigEndian: true), len >= 2 else { break segments }
                if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) { sawFrame = true }
                if marker == 0xE1, date == nil { date = try exifDate(reader, segment: pos + 4, length: UInt64(len) - 2) }
                pos += 2 + UInt64(len)
                if marker == 0xDA {
                    sawScan = true
                    let scan = try scanEntropyCoded(reader, from: pos, limit: limit)
                    suspiciousBlocks += scan.suspiciousBlocks
                    guard let next = scan.nextMarker else {
                        pos = scan.stoppedAt
                        break segments
                    }
                    pos = next
                }
            }
        }

        // No EOI: the end of the file is missing (truncated, overwritten, or fragmented).
        guard sawFrame, sawScan else { return nil }
        return CarveResult(format: "jpeg", length: max(0, min(pos, limit) - start), confidence: .low,
                           note: "The end of the image is missing, so it's probably cut off.", date: date)
    }

    /// Scans entropy-coded data from `from`. Returns the offset of the next real marker's 0xFF, or
    /// `nil` (with where it stopped) if the data ends or turns invalid first.
    private func scanEntropyCoded(_ reader: CarveReader, from: UInt64, limit: UInt64)
        throws -> (nextMarker: UInt64?, stoppedAt: UInt64, suspiciousBlocks: Int) {
        var histogram = [Int](repeating: 0, count: 256)
        var inBlock = 0
        var suspicious = 0
        var o = from
        var pendingFF = false

        while o < limit, let (pageStart, page) = try reader.page(containing: o) {
            let startIndex = Int(o - pageStart)
            let endIndex = min(page.count, Int(limit - pageStart))
            var result: UInt64?
            var invalidAt: UInt64?
            page.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var i = startIndex
                while i < endIndex {
                    let b = raw[i]
                    histogram[Int(b)] += 1
                    inBlock += 1
                    if inBlock == Self.entropyBlock {
                        if entropy(histogram, total: inBlock) < Self.minimumScanEntropy { suspicious += 1 }
                        histogram = [Int](repeating: 0, count: 256)
                        inBlock = 0
                    }
                    if pendingFF {
                        pendingFF = false
                        switch b {
                        case 0x00, 0xD0...0xD7: break                    // stuffing / restart
                        case 0xFF: pendingFF = true                       // fill byte
                        case 0xC0...0xFE, 0x01:                           // a real marker (incl. EOI)
                            result = pageStart + UInt64(i) - 1
                            return
                        default:
                            invalidAt = pageStart + UInt64(i) - 1
                            return
                        }
                    } else if b == 0xFF {
                        pendingFF = true
                    }
                    i += 1
                }
            }
            if let result {
                // A trailing partial block that is all low-entropy counts too (e.g. zeros at the end).
                return (result, result, suspicious)
            }
            if let invalidAt { return (nil, invalidAt, suspicious) }
            o = pageStart + UInt64(endIndex)
            if endIndex < page.count { break }
        }
        return (nil, min(o, limit), suspicious)
    }

    /// DateTimeOriginal from an APP1 "Exif\0\0" segment.
    private func exifDate(_ reader: CarveReader, segment: UInt64, length: UInt64) throws -> Date? {
        guard length > 14, try reader.bytes(at: segment, count: 6) == Data("Exif\0\0".utf8) else { return nil }
        return try TIFFStructure.parse(reader, base: segment + 6, limit: length - 6)?.dateTaken
    }
}
