import Foundation
import LazarusCore

/// FAT12/16/32 BIOS Parameter Block.
struct FATBootSector {
    enum Kind {
        case fat12, fat16, fat32
        var detected: DetectedFilesystem {
            switch self {
            case .fat12: .fat12
            case .fat16: .fat16
            case .fat32: .fat32
            }
        }
    }

    let bytesPerSector: UInt64
    let sectorsPerCluster: UInt64
    let reservedSectors: UInt64
    let fatCount: UInt64
    let rootEntryCount: UInt64
    let totalSectors: UInt64
    let fatSectors: UInt64
    let rootCluster: UInt32
    let kind: Kind
    let clusterCount: UInt32

    /// Validates the BPB. Returns `nil` for anything that isn't a plausible FAT boot sector.
    init?(_ b: Data) {
        guard b.count >= 512, b[510] == 0x55, b[511] == 0xAA, b[0] == 0xEB || b[0] == 0xE9 else { return nil }
        let bps = UInt64(b.le16(11))
        let spc = UInt64(b[13])
        guard [512, 1024, 2048, 4096].contains(bps), spc > 0, spc & (spc - 1) == 0 else { return nil }
        let reserved = UInt64(b.le16(14)), fats = UInt64(b[16]), rootEntries = UInt64(b.le16(17))
        let total = b.le16(19) != 0 ? UInt64(b.le16(19)) : UInt64(b.le32(32))
        let fatSize = b.le16(22) != 0 ? UInt64(b.le16(22)) : UInt64(b.le32(36))
        guard reserved >= 1, (1...2).contains(fats), fatSize > 0, total > 0 else { return nil }

        let rootDirSectors = (rootEntries * 32 + bps - 1) / bps
        let metadata = reserved + fats * fatSize + rootDirSectors
        guard total > metadata else { return nil }
        let clusters = (total - metadata) / spc
        // The FAT type is defined by the cluster count alone (Microsoft FAT specification).
        let kind: Kind = clusters < 4085 ? .fat12 : clusters < 65525 ? .fat16 : .fat32
        guard kind != .fat32 || rootEntries == 0 else { return nil }

        bytesPerSector = bps; sectorsPerCluster = spc; reservedSectors = reserved; fatCount = fats
        rootEntryCount = rootEntries; totalSectors = total; fatSectors = fatSize
        rootCluster = kind == .fat32 ? b.le32(44) : 0
        self.kind = kind
        clusterCount = UInt32(clusters)
    }
}

/// Finds deleted files and folders on a FAT12/16/32 volume.
///
/// Deleting a file marks its directory entries (short name and any long-name entries) with 0xE5
/// and frees its cluster chain. The name (bar the short name's first character), size, timestamps
/// and first cluster all survive until the entries are reused.
final class FATParser: ClusterVolume {
    private let r: PagedReader
    private let base: UInt64
    private let bpb: FATBootSector
    let clusterSize: UInt64
    private let fatOffset: UInt64
    private let rootDirOffset: UInt64
    private let dataOffset: UInt64
    var clusterLimit: UInt32 { bpb.clusterCount + 2 }

    init?(reader: PagedReader, base: UInt64) throws {
        guard let bpb = FATBootSector(try reader.bytes(at: base, count: 512)) else { return nil }
        r = reader
        self.base = base
        self.bpb = bpb
        clusterSize = bpb.bytesPerSector * bpb.sectorsPerCluster
        fatOffset = base + bpb.reservedSectors * bpb.bytesPerSector
        rootDirOffset = fatOffset + bpb.fatCount * bpb.fatSectors * bpb.bytesPerSector
        dataOffset = rootDirOffset + (bpb.rootEntryCount * 32 + bpb.bytesPerSector - 1) / bpb.bytesPerSector * bpb.bytesPerSector
    }

    var kind: DetectedFilesystem { bpb.kind.detected }

    // MARK: ClusterVolume

    func offset(ofCluster c: UInt32) -> UInt64 { dataOffset + UInt64(c - 2) * clusterSize }

    func isFree(_ c: UInt32) throws -> Bool { try fatEntry(c) == 0 }

    private func fatEntry(_ c: UInt32) throws -> UInt32 {
        switch bpb.kind {
        case .fat32: return try r.le32(fatOffset + UInt64(c) * 4) & 0x0FFF_FFFF
        case .fat16: return UInt32(try r.le16(fatOffset + UInt64(c) * 2))
        case .fat12:
            let v = UInt32(try r.le16(fatOffset + UInt64(c) + UInt64(c) / 2))
            return c & 1 == 1 ? v >> 4 : v & 0x0FFF
        }
    }

    private var endOfChain: UInt32 {
        switch bpb.kind {
        case .fat32: 0x0FFF_FFF8
        case .fat16: 0xFFF8
        case .fat12: 0xFF8
        }
    }

    /// The live cluster chain starting at `start`.
    private func chain(_ start: UInt32) throws -> [UInt32] {
        var out: [UInt32] = []
        var seen = Set<UInt32>()
        var c = start
        while c >= 2, c < clusterLimit, seen.insert(c).inserted, out.count < 1 << 20 {
            out.append(c)
            let next = try fatEntry(c)
            if next >= endOfChain || next < 2 { break }
            c = next
        }
        return out
    }

    // MARK: Walking

    private enum DirectoryData {
        /// FAT12/16 root directory: a fixed region before the data area.
        case fixedRoot
        /// A live directory: follow its cluster chain.
        case chain(UInt32)
        /// A deleted directory: its chain is gone, so read clusters from its start while they're free.
        case deleted(UInt32)
    }

    func enumerateDeleted(_ sink: ParseSink) async throws {
        var queue: [(DirectoryData, path: String, insideDeleted: Bool)] =
            [(bpb.kind == .fat32 ? .chain(bpb.rootCluster) : .fixedRoot, "", false)]
        var visited = Set<UInt32>()
        var done = 0

        while !queue.isEmpty {
            let (dir, path, insideDeleted) = queue.removeFirst()
            try await sink.checkpoint()
            let entries = try readDirectory(dir)
            try parse(entries, path: path, insideDeleted: insideDeleted, sink: sink) { child, childPath, childDeleted in
                guard visited.insert(child).inserted else { return }
                queue.append((childDeleted ? .deleted(child) : .chain(child), childPath, insideDeleted || childDeleted))
            }
            done += 1
            sink.progress(Double(done) / Double(done + queue.count))
        }
    }

    private func readDirectory(_ dir: DirectoryData) throws -> Data {
        switch dir {
        case .fixedRoot:
            return try r.bytes(at: rootDirOffset, count: Int(bpb.rootEntryCount * 32))
        case .chain(let start):
            return try chain(start).reduce(into: Data()) { $0.append(try r.bytes(at: offset(ofCluster: $1), count: Int(clusterSize))) }
        case .deleted(let start):
            var out = Data()
            var c = start
            // Read up to 64 clusters while they're free and the entries haven't ended.
            while c < clusterLimit, out.count < Int(clusterSize) * 64, try isFree(c) {
                let cluster = try r.bytes(at: offset(ofCluster: c), count: Int(clusterSize))
                out.append(cluster)
                if stride(from: 0, to: cluster.count, by: 32).contains(where: { cluster[cluster.startIndex + $0] == 0 }) { break }
                c += 1
            }
            return out
        }
    }

    private struct LFNPart {
        let checksum: UInt8
        let units: [UInt16]
    }

    private func parse(_ data: Data, path: String, insideDeleted: Bool, sink: ParseSink,
                       subdirectory: (UInt32, String, Bool) -> Void) throws {
        var lfn: [LFNPart] = []
        for o in stride(from: 0, to: data.count - 31, by: 32) {
            let e = data.subdata(in: data.startIndex + o..<data.startIndex + o + 32)
            let first = e.byte(0)
            if first == 0x00 { break }  // end of directory
            let attr = e.byte(11)
            if attr & 0x3F == 0x0F {  // long-name entry
                let units = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30].map { e.le16($0) }
                lfn.append(LFNPart(checksum: e.byte(13), units: units))
                continue
            }
            defer { lfn.removeAll() }
            if first == 0x2E || attr & 0x08 != 0 { continue }  // "." / ".." / volume label

            let deleted = first == 0xE5
            let isDirectory = attr & 0x10 != 0
            let sfn = Array(e.prefix(11))
            let name = longName(lfn, sfn: sfn, deleted: deleted) ?? shortName(sfn, caseFlags: e.byte(12), deleted: deleted)
            let cluster = bpb.kind == .fat32 ? UInt32(e.le16(20)) << 16 | UInt32(e.le16(26)) : UInt32(e.le16(26))
            let childPath = joinPath(path, name)

            if isDirectory {
                if cluster >= 2, cluster < clusterLimit { subdirectory(cluster, childPath, deleted) }
                continue
            }
            // Everything inside a deleted folder is deleted too, whatever its entry says.
            guard deleted || insideDeleted, !isMacMetadata(name) else { continue }
            let size = UInt64(e.le32(28))
            guard let location = try ClusterRecovery.locate(start: cluster, size: size, on: self) else { continue }
            try sink.emit(RecoverableItem(
                name: name, path: path, format: formatFromExtension(name), size: size, extents: location.extents,
                created: DOSTime.date(date: e.le16(16), time: e.le16(14), centiseconds: e.byte(13)),
                modified: DOSTime.date(date: e.le16(24), time: e.le16(22)),
                origin: .filesystem, confidence: location.confidence, isDeleted: true, note: location.note
            ))
        }
    }

    /// Joins long-name parts (stored last-part-first just before the short entry). For a deleted
    /// file the short name's first byte is gone, so the checksum is tried with every possible
    /// first byte. A match ties the long name to this entry.
    private func longName(_ parts: [LFNPart], sfn: [UInt8], deleted: Bool) -> String? {
        guard let checksum = parts.last?.checksum, parts.allSatisfy({ $0.checksum == checksum }) else { return nil }
        let matches: Bool
        if deleted {
            matches = (0...255).contains { b in Self.checksum([UInt8(b)] + sfn.dropFirst()) == checksum }
        } else {
            matches = Self.checksum(sfn) == checksum
        }
        guard matches else { return nil }
        let units = parts.reversed().flatMap(\.units).prefix { $0 != 0x0000 && $0 != 0xFFFF }
        let name = String(decoding: units, as: UTF16.self)
        return name.isEmpty ? nil : name
    }

    static func checksum(_ sfn: [UInt8]) -> UInt8 {
        sfn.reduce(UInt8(0)) { (($0 & 1) << 7 | $0 >> 1) &+ $1 }
    }

    private func shortName(_ sfn: [UInt8], caseFlags: UInt8, deleted: Bool) -> String {
        var baseBytes = Array(sfn[0..<8])
        if deleted { baseBytes[0] = UInt8(ascii: "_") }  // the real first character is lost
        else if baseBytes[0] == 0x05 { baseBytes[0] = 0xE5 }
        func decode(_ bytes: [UInt8], lower: Bool) -> String {
            let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let latin = s.isEmpty || bytes.allSatisfy({ $0 < 0x80 }) ? s : String(bytes.map { Character(Unicode.Scalar($0)) }).trimmingCharacters(in: .whitespaces)
            return lower ? latin.lowercased() : latin
        }
        let stem = decode(baseBytes, lower: caseFlags & 0x08 != 0)
        let ext = decode(Array(sfn[8..<11]), lower: caseFlags & 0x10 != 0)
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }
}

/// Format identifier from a file name's extension, for categorising quick-scan results.
func formatFromExtension(_ name: String) -> String {
    let ext = (name as NSString).pathExtension.lowercased()
    switch ext {
    case "jpg", "jpeg", "jpe": return "jpeg"
    case "tif", "tiff": return "tiff"
    case "heif": return "heic"
    case "": return "file"
    default: return ext
    }
}
