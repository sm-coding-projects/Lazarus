import Foundation
import LazarusCore

/// Finds deleted files and folders on an exFAT volume.
///
/// A file is a set of directory entries: a File entry (0x85), a Stream Extension (0xC0) and one or
/// more File Name entries (0xC1). Deleting it clears the in-use bit (0x80) of each, giving 0x05,
/// 0x40 and 0x41, and frees its clusters in the allocation bitmap. Everything else survives: the
/// full Unicode name, size, timestamps, first cluster, and the NoFatChain flag that says whether the
/// file was stored contiguously. For fragmented files the FAT chain often survives too, since
/// exFAT treats the bitmap, not the FAT, as authoritative.
final class ExFATParser: ClusterVolume {
    private let r: PagedReader
    private let base: UInt64
    let clusterSize: UInt64
    private let fatOffset: UInt64
    private let heapOffset: UInt64
    private let clusterCount: UInt32
    private let rootCluster: UInt32
    private var bitmap = Data()
    var clusterLimit: UInt32 { clusterCount + 2 }

    init?(reader: PagedReader, base: UInt64) throws {
        let b = try reader.bytes(at: base, count: 512)
        guard b.count == 512, b.subdata(in: 3..<11) == Data("EXFAT   ".utf8) else { return nil }
        let sectorShift = b[108], clusterShift = b[109]
        guard (9...12).contains(sectorShift), Int(sectorShift) + Int(clusterShift) <= 25 else { return nil }
        let sector = UInt64(1) << sectorShift
        r = reader
        self.base = base
        clusterSize = sector << clusterShift
        fatOffset = base + UInt64(b.le32(80)) * sector
        heapOffset = base + UInt64(b.le32(88)) * sector
        clusterCount = b.le32(92)
        rootCluster = b.le32(96)
        guard rootCluster >= 2, rootCluster < clusterCount + 2 else { return nil }
        try loadBitmap()
    }

    // MARK: ClusterVolume

    func offset(ofCluster c: UInt32) -> UInt64 { heapOffset + UInt64(c - 2) * clusterSize }

    func isFree(_ c: UInt32) throws -> Bool {
        let bit = Int(c - 2)
        guard bit / 8 < bitmap.count else { return true }
        return bitmap[bitmap.startIndex + bit / 8] & (1 << UInt8(bit % 8)) == 0
    }

    private func fatEntry(_ c: UInt32) throws -> UInt32 { try r.le32(fatOffset + UInt64(c) * 4) }

    private func chain(_ start: UInt32, maxClusters: UInt64 = 1 << 20) throws -> [UInt32] {
        var out: [UInt32] = []
        var seen = Set<UInt32>()
        var c = start
        while c >= 2, c < clusterLimit, seen.insert(c).inserted, UInt64(out.count) < maxClusters {
            out.append(c)
            let next = try fatEntry(c)
            if next >= 0xFFFF_FFF7 || next < 2 { break }
            c = next
        }
        return out
    }

    /// The allocation bitmap is a file listed in the root directory (entry type 0x81).
    private func loadBitmap() throws {
        let root = try readChain(rootCluster, contiguousLength: nil)
        for o in stride(from: 0, to: root.count - 31, by: 32) where root.byte(o) == 0x81 {
            let first = root.le32(o + 20), length = root.le64(o + 24)
            guard length <= 64 << 20 else { return }  // 64 MiB bitmap ≈ 512M clusters; anything bigger is corrupt
            bitmap = try readExtent(first: first, length: length, contiguous: true)
            return
        }
    }

    private func readChain(_ start: UInt32, contiguousLength: UInt64?) throws -> Data {
        if let length = contiguousLength { return try readExtent(first: start, length: length, contiguous: true) }
        return try chain(start).reduce(into: Data()) { $0.append(try r.bytes(at: offset(ofCluster: $1), count: Int(clusterSize))) }
    }

    private func readExtent(first: UInt32, length: UInt64, contiguous: Bool) throws -> Data {
        guard first >= 2, first < clusterLimit else { return Data() }
        return try r.bytes(at: offset(ofCluster: first), count: Int(min(length, 64 << 20)))
    }

    // MARK: Walking

    private struct Directory {
        let first: UInt32
        /// Byte length when stored contiguously (NoFatChain), else nil (follow the FAT).
        let contiguousLength: UInt64?
        let path: String
        let deleted: Bool
    }

    func enumerateDeleted(_ sink: ParseSink) async throws {
        var queue = [Directory(first: rootCluster, contiguousLength: nil, path: "", deleted: false)]
        var visited: Set<UInt32> = [rootCluster]
        var done = 0
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            try await sink.checkpoint()
            let data = try directoryData(dir)
            try parse(data, in: dir, sink: sink) { child in
                if visited.insert(child.first).inserted { queue.append(child) }
            }
            done += 1
            sink.progress(Double(done) / Double(done + queue.count))
        }
    }

    private func directoryData(_ dir: Directory) throws -> Data {
        if let length = dir.contiguousLength { return try readExtent(first: dir.first, length: length, contiguous: true) }
        if !dir.deleted { return try readChain(dir.first, contiguousLength: nil) }
        // A deleted, FAT-chained directory: use the chain if it survived, else just its first cluster.
        let clusters = try chain(dir.first, maxClusters: 64)
        return try clusters.reduce(into: Data()) { $0.append(try r.bytes(at: offset(ofCluster: $1), count: Int(clusterSize))) }
    }

    private func parse(_ data: Data, in dir: Directory, sink: ParseSink, subdirectory: (Directory) -> Void) throws {
        var o = 0
        while o + 32 <= data.count {
            let type = data.byte(o)
            if type == 0x00 { break }  // end of directory
            // A File entry, in use (0x85) or deleted (0x05), starts a set.
            guard type & 0x7F == 0x05 else { o += 32; continue }
            let deleted = type & 0x80 == 0
            let secondaryCount = Int(data.byte(o + 1))
            guard secondaryCount >= 2, o + 32 * (secondaryCount + 1) <= data.count else { o += 32; continue }

            let file = data.subdata(in: data.startIndex + o..<data.startIndex + o + 32)
            let stream = data.subdata(in: data.startIndex + o + 32..<data.startIndex + o + 64)
            // The stream entry must match the File entry's state (0xC0 live, 0x40 deleted).
            guard stream.byte(0) & 0x7F == 0x40, (stream.byte(0) & 0x80 == 0) == deleted else { o += 32; continue }

            let nameLength = Int(stream.byte(3))
            var units: [UInt16] = []
            for k in 2...secondaryCount {
                let n = o + 32 * k
                guard data.byte(n) & 0x7F == 0x41 else { break }
                units += stride(from: 2, to: 32, by: 2).map { data.le16(n + $0) }
            }
            let name = String(decoding: units.prefix(nameLength), as: UTF16.self)
            o += 32 * (secondaryCount + 1)
            guard !name.isEmpty else { continue }

            let isDirectory = file.le16(4) & 0x10 != 0
            let noFatChain = stream.byte(1) & 0x02 != 0
            let first = stream.le32(20)
            let dataLength = stream.le64(24)
            let validLength = stream.le64(8)
            let childPath = joinPath(dir.path, name)

            if isDirectory {
                if first >= 2, first < clusterLimit, dataLength > 0 {
                    subdirectory(Directory(first: first, contiguousLength: noFatChain ? dataLength : nil,
                                           path: childPath, deleted: deleted || dir.deleted))
                }
                continue
            }
            guard deleted || dir.deleted, !isMacMetadata(name) else { continue }
            let size = validLength > 0 && validLength <= dataLength ? validLength : dataLength
            guard let location = try locate(first: first, size: size, noFatChain: noFatChain) else { continue }

            try sink.emit(RecoverableItem(
                name: name, path: dir.path, format: formatFromExtension(name), size: size, extents: location.extents,
                created: Self.timestamp(file, at: 8, centiseconds: 20, utcOffset: 22),
                modified: Self.timestamp(file, at: 12, centiseconds: 21, utcOffset: 23),
                origin: .filesystem, confidence: location.confidence, isDeleted: true, note: location.note
            ))
        }
    }

    /// Uses the surviving FAT chain for fragmented files when it's intact and the right length.
    /// Otherwise falls back to the shared free-space heuristics.
    private func locate(first: UInt32, size: UInt64, noFatChain: Bool) throws -> DataLocation? {
        guard size > 0, first >= 2, first < clusterLimit else { return nil }
        if !noFatChain {
            let needed = (size + clusterSize - 1) / clusterSize
            let clusters = try chain(first, maxClusters: needed + 1)
            if UInt64(clusters.count) == needed, try clusters.allSatisfy(isFree) {
                let contiguous = zip(clusters, clusters.dropFirst()).allSatisfy { $1 == $0 + 1 }
                return DataLocation(extents: ClusterRecovery.extents(clusters, size: size, on: self), confidence: .high,
                                    note: contiguous ? nil : "Reassembled from the file's original cluster chain.")
            }
        }
        return try ClusterRecovery.locate(start: first, size: size, on: self)
    }

    /// exFAT timestamp: DOS date/time (32 bits), 10 ms increments, and a UTC offset in 15-minute
    /// units (valid when bit 7 is set).
    static func timestamp(_ e: Data, at o: Int, centiseconds: Int, utcOffset: Int) -> Date? {
        let packed = e.le32(o)
        let tz = e.byte(utcOffset)
        let offsetMinutes: Int? = tz & 0x80 != 0 ? Int(Int8(bitPattern: (tz & 0x7F) << 1) >> 1) * 15 : nil
        return DOSTime.date(date: UInt16(packed >> 16), time: UInt16(packed & 0xFFFF),
                            centiseconds: e.byte(centiseconds), utcOffsetMinutes: offsetMinutes)
    }
}
