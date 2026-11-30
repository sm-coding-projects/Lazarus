import DiskAccess
import Foundation
import LazarusCore

/// What a format carver concluded about a candidate header.
public struct CarveResult: Equatable, Sendable {
    /// Format identifier, e.g. "jpeg", "docx", "cr3" (see `FileCategory(format:)`).
    public var format: String
    public var length: UInt64
    public var confidence: Confidence
    public var note: String?
    /// Capture/creation date found inside the file (EXIF, etc.).
    public var date: Date?

    public init(format: String, length: UInt64, confidence: Confidence, note: String? = nil, date: Date? = nil) {
        self.format = format; self.length = length; self.confidence = confidence; self.note = note; self.date = date
    }
}

/// Recognises one family of file formats.
public protocol FormatCarver: Sendable {
    /// Quick test on the first bytes at an aligned offset (`bytes` holds at least 16 bytes, or
    /// whatever is left of the device).
    func matches(_ bytes: UnsafeRawBufferPointer) -> Bool

    /// Follows the file's structure from `offset` to find its length. Returns `nil` if this isn't a
    /// real file of this format (a decoy or a coincidental byte match).
    func carve(at offset: UInt64, reader: CarveReader) throws -> CarveResult?
}

/// The deep-scan consumer: checks every sector-aligned offset against the known signatures and,
/// on a match, lets the format's carver work out the file's extent.
///
/// Files on a filesystem start at cluster boundaries, which are always sector-aligned, so checking
/// only aligned offsets loses nothing for deleted files. It cuts false positives and CPU use by
/// orders of magnitude. Carving assumes a deleted file's data is contiguous, which is true for most
/// files. Fragmented files are reported with reduced confidence where the format allows detecting it.
public final class SignatureCarver: ChunkConsumer {
    public static let standardCarvers: [FormatCarver] = [
        JPEGCarver(), PNGCarver(), PDFCarver(), ZIPCarver(), BMFFCarver(), TIFFCarver(),
    ]

    /// Signatures are checked at aligned offsets only, so no bytes need repeating across chunks.
    public let lookbehind = 0
    private let carvers: [FormatCarver]
    private let alignment: UInt64
    private var reader: CarveReader?
    /// Offsets below this are inside a file already carved with high confidence. Headers there are
    /// embedded content (e.g. a JPEG preview inside a RAW file), not separate files.
    private var skipUntil: UInt64 = 0
    private var counters: [String: Int] = [:]

    public init(carvers: [FormatCarver] = SignatureCarver.standardCarvers, alignment: Int = 512) {
        self.carvers = carvers
        self.alignment = UInt64(max(1, alignment))
    }

    public func consume(_ chunk: Chunk, context: ScanContext) throws {
        let reader = self.reader ?? CarveReader(size: context.device.size) { try context.read(at: $0, count: $1) }
        self.reader = reader
        reader.seed(chunk.data, at: chunk.offset)

        let chunkEnd = chunk.offset + UInt64(chunk.data.count)
        let fresh = chunk.offset + UInt64(chunk.freshStart)
        var pos = (fresh + alignment - 1) / alignment * alignment

        try chunk.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            while pos < chunkEnd {
                if pos >= skipUntil {
                    let i = Int(pos - chunk.offset)
                    if i + 16 <= raw.count {
                        try tryCarvers(head: UnsafeRawBufferPointer(rebasing: raw[i..<i + 16]), at: pos, reader: reader, context: context)
                    } else {
                        // Last sector of the chunk: fetch the header through the reader.
                        let bytes = try reader.bytes(at: pos, count: 16)
                        try bytes.withUnsafeBytes { try tryCarvers(head: $0, at: pos, reader: reader, context: context) }
                    }
                }
                pos += alignment
            }
        }
    }

    public func finish(context: ScanContext) throws {}

    private func tryCarvers(head: UnsafeRawBufferPointer, at pos: UInt64, reader: CarveReader, context: ScanContext) throws {
        for carver in carvers where carver.matches(head) {
            if let result = try carver.carve(at: pos, reader: reader) {
                try report(result, at: pos, context: context)
                return
            }
        }
    }

    private func report(_ result: CarveResult, at offset: UInt64, context: ScanContext) throws {
        let n = (counters[result.format] ?? 0) + 1
        counters[result.format] = n
        let ext = FormatNames.fileExtension(result.format)
        try context.report(RecoverableItem(
            name: "\(FormatNames.label(result.format)) \(String(format: "%06d", n)).\(ext)",
            format: result.format,
            size: result.length,
            extents: [Extent(offset: offset, length: result.length)],
            modified: result.date,
            origin: .carved,
            confidence: result.confidence,
            note: result.note
        ))
        if result.confidence == .high {
            skipUntil = max(skipUntil, offset + result.length)
        }
    }
}

enum FormatNames {
    static func fileExtension(_ format: String) -> String {
        switch format {
        case "jpeg": "jpg"
        case "tiff": "tif"
        default: format
        }
    }

    static func label(_ format: String) -> String {
        switch format {
        case "docx": "Word Document"
        case "xlsx": "Excel Workbook"
        case "pptx": "PowerPoint Presentation"
        default: format.uppercased()
        }
    }
}

extension UnsafeRawBufferPointer {
    /// `true` if the buffer starts with `prefix` at `offset`.
    func has(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
        guard offset + prefix.count <= count else { return false }
        for (i, b) in prefix.enumerated() where self[offset + i] != b { return false }
        return true
    }
}
