import CryptoKit
import DiskAccess
import Foundation

// MARK: - Items

/// A contiguous run of bytes on the scanned device, relative to the start of the scan target.
public struct Extent: Codable, Hashable, Sendable {
    public var offset: UInt64
    public var length: UInt64

    public init(offset: UInt64, length: UInt64) {
        self.offset = offset
        self.length = length
    }

    public var end: UInt64 { offset + length }
}

public enum ItemOrigin: String, Codable, Sendable {
    /// Found via filesystem metadata (quick scan): has its original name and path.
    case filesystem
    /// Found by signature carving (deep scan): generated name, no path.
    case carved
}

/// How likely the bytes on disk are the complete, intact file.
public enum Confidence: Int, Codable, Sendable, Comparable, CaseIterable {
    /// Header found, but the end or structure couldn't be validated (e.g. truncated, overwritten).
    case low = 1
    /// Structure looks plausible, but some data may be stale (e.g. clusters possibly reused).
    case medium = 2
    /// Metadata and contents agree; extents are unallocated and the structure validates.
    case high = 3

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public enum FileCategory: String, Codable, Sendable, CaseIterable {
    case photo, raw, video, document, archive, other

    /// Maps a format identifier (as used in the test manifest and by carvers) to a category.
    public init(format: String) {
        switch format.lowercased() {
        case "jpeg", "jpg", "png", "heic", "heif", "gif", "tiff", "bmp", "webp": self = .photo
        case "cr2", "cr3", "nef", "arw", "dng", "raf", "orf", "rw2": self = .raw
        case "mp4", "mov", "m4v", "avi", "mkv": self = .video
        case "pdf", "docx", "xlsx", "pptx", "doc", "xls", "txt", "rtf": self = .document
        case "zip", "rar", "7z", "gz", "tar": self = .archive
        default: self = .other
        }
    }
}

/// Something a scanner found that may be recoverable.
public struct RecoverableItem: Codable, Hashable, Sendable {
    /// Original file name, or a generated one for carved files (e.g. "JPEG 000123.jpg").
    public var name: String
    /// Original parent directory ("/"-separated, relative to the volume root), if known.
    public var path: String?
    /// Format identifier, e.g. "jpeg", "docx", "cr3".
    public var format: String
    public var size: UInt64
    /// Where the bytes are. Their lengths sum to `size` (the last extent may be trimmed).
    public var extents: [Extent]
    public var created: Date?
    public var modified: Date?
    public var origin: ItemOrigin
    public var confidence: Confidence
    /// Deleted (vs. still present in the filesystem). Carved items are always `true`.
    public var isDeleted: Bool
    /// Human-readable caveat, e.g. "First cluster has been reused".
    public var note: String?

    public init(name: String, path: String? = nil, format: String, size: UInt64, extents: [Extent],
                created: Date? = nil, modified: Date? = nil, origin: ItemOrigin, confidence: Confidence,
                isDeleted: Bool = true, note: String? = nil) {
        self.name = name; self.path = path; self.format = format; self.size = size; self.extents = extents
        self.created = created; self.modified = modified; self.origin = origin; self.confidence = confidence
        self.isDeleted = isDeleted; self.note = note
    }

    public var category: FileCategory { FileCategory(format: format) }
}

/// An item as stored in a `ResultStore`, with its row ID.
public struct StoredItem: Hashable, Sendable, Identifiable {
    public let id: Int64
    public let item: RecoverableItem
}

// MARK: - Scan record

public enum ScanMode: String, Codable, Sendable {
    case quick, deep
}

public enum ScanStatus: String, Codable, Sendable {
    /// Still running. If a saved scan says this, the app quit or crashed mid-scan.
    case running
    case completed
    case cancelled
    /// The drive was removed during the scan.
    case disconnected
    case failed

    public var isFinished: Bool { self != .running }
}

/// Identifies the scanned device, so a reopened scan can confirm the same drive is attached
/// before recovering from it.
public struct SourceIdentity: Codable, Hashable, Sendable {
    public var displayName: String
    public var model: String?
    /// BSD name at scan time. Informational only: BSD names change between connections.
    public var bsdName: String?
    /// "Entire drive" or the volume name.
    public var targetDescription: String
    public var size: UInt64
    public var blockSize: Int
    /// SHA-256 of the first MiB of the target (or less, if the target is smaller).
    public var headerSHA256: String

    public init(displayName: String, model: String?, bsdName: String?, targetDescription: String,
                size: UInt64, blockSize: Int, headerSHA256: String) {
        self.displayName = displayName; self.model = model; self.bsdName = bsdName
        self.targetDescription = targetDescription; self.size = size; self.blockSize = blockSize
        self.headerSHA256 = headerSHA256
    }

    public static let fingerprintLength = 1 << 20

    public static func fingerprint(of device: BlockDevice) throws -> String {
        let head = try device.read(at: 0, count: Int(min(UInt64(fingerprintLength), device.size)))
        return SHA256.hash(data: head).map { String(format: "%02x", $0) }.joined()
    }

    /// True if `device` looks like the same target: same size and same first MiB.
    /// The header can legitimately change (e.g. a volume was mounted and its superblock updated),
    /// so callers should offer to continue anyway rather than refusing outright.
    public func matches(_ device: BlockDevice) throws -> Bool {
        try device.size == size && Self.fingerprint(of: device) == headerSHA256
    }
}

/// Everything about a scan except its items. Stored as JSON in the result file.
public struct ScanRecord: Codable, Hashable, Sendable {
    public var id: UUID
    public var mode: ScanMode
    public var source: SourceIdentity
    public var appVersion: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var status: ScanStatus
    public var bytesScanned: UInt64
    public var totalBytes: UInt64
    /// Total bytes that couldn't be read (bad sectors).
    public var unreadableBytes: UInt64
    public var errorMessage: String?

    public init(id: UUID = UUID(), mode: ScanMode, source: SourceIdentity, appVersion: String,
                startedAt: Date = Date(), status: ScanStatus = .running, totalBytes: UInt64) {
        self.id = id; self.mode = mode; self.source = source; self.appVersion = appVersion
        self.startedAt = startedAt; self.status = status; self.bytesScanned = 0
        self.totalBytes = totalBytes; self.unreadableBytes = 0
    }
}
