import Foundation
import LazarusCore

// MARK: - Little-endian helpers

extension PagedReader {
    func le16(_ o: UInt64) throws -> UInt16 {
        guard let v = try u16(o, bigEndian: false) else { throw ParseError.truncated(o) }
        return v
    }

    func le32(_ o: UInt64) throws -> UInt32 {
        guard let v = try u32(o, bigEndian: false) else { throw ParseError.truncated(o) }
        return v
    }

    func le64(_ o: UInt64) throws -> UInt64 {
        guard let v = try u64(o, bigEndian: false) else { throw ParseError.truncated(o) }
        return v
    }

    func byte(_ o: UInt64) throws -> UInt8 {
        guard let v = try u8(o) else { throw ParseError.truncated(o) }
        return v
    }
}

extension Data {
    func le16(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8 }
    func le32(_ i: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + i + $1]) << (8 * UInt32($1)) } }
    func le64(_ i: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(self[startIndex + i + $1]) << (8 * UInt64($1)) } }
    func byte(_ i: Int) -> UInt8 { self[startIndex + i] }
}

enum ParseError: Error {
    case truncated(UInt64)
    case invalid(String)
}

// MARK: - Filesystem detection

public enum DetectedFilesystem: String, Sendable, Equatable {
    case exFAT, fat12, fat16, fat32, ntfs, hfsPlus, apfs, unknown

    /// Filesystems quick scan can currently parse.
    public var isSupported: Bool {
        switch self {
        case .exFAT, .fat12, .fat16, .fat32: true
        default: false
        }
    }

    public var displayName: String {
        switch self {
        case .exFAT: "exFAT"
        case .fat12: "FAT12"
        case .fat16: "FAT16"
        case .fat32: "FAT32"
        case .ntfs: "NTFS"
        case .hfsPlus: "HFS+"
        case .apfs: "APFS"
        case .unknown: "Unknown"
        }
    }
}

enum Probe {
    /// Identifies the filesystem whose volume starts at `base`.
    static func detect(_ r: PagedReader, at base: UInt64) throws -> DetectedFilesystem {
        let boot = try r.bytes(at: base, count: 512)
        guard boot.count == 512 else { return .unknown }
        if boot.subdata(in: 3..<11) == Data("EXFAT   ".utf8) { return .exFAT }
        if boot.subdata(in: 3..<11) == Data("NTFS    ".utf8) { return .ntfs }
        if boot.subdata(in: 32..<36) == Data("NXSB".utf8) { return .apfs }
        let hfs = try r.bytes(at: base + 1024, count: 2)
        if hfs == Data("H+".utf8) || hfs == Data("HX".utf8) { return .hfsPlus }
        if let bpb = FATBootSector(boot) { return bpb.kind.detected }
        return .unknown
    }
}

// MARK: - Partition tables

public struct VolumeLocation: Equatable, Sendable {
    public var offset: UInt64
    public var length: UInt64
    /// Partition label (GPT) or nil.
    public var name: String?
}

enum PartitionTable {
    /// The volumes on a device: the whole device if a filesystem starts at offset 0 (a volume or an
    /// unpartitioned "superfloppy" disk), otherwise the GPT or MBR partitions.
    static func volumes(_ r: PagedReader, blockSize: Int) throws -> [VolumeLocation] {
        if try Probe.detect(r, at: 0) != .unknown {
            return [VolumeLocation(offset: 0, length: r.size)]
        }
        for sector in Set([UInt64(blockSize), 512, 4096]).sorted() {
            if let gpt = try gpt(r, sectorSize: sector) { return gpt }
        }
        return try mbr(r) ?? []
    }

    static func gpt(_ r: PagedReader, sectorSize: UInt64) throws -> [VolumeLocation]? {
        guard try r.bytes(at: sectorSize, count: 8) == Data("EFI PART".utf8) else { return nil }
        let entriesLBA = try r.le64(sectorSize + 72)
        let count = min(try r.le32(sectorSize + 80), 1024)
        let entrySize = UInt64(try r.le32(sectorSize + 84))
        guard entrySize >= 128 else { return nil }
        var out: [VolumeLocation] = []
        for i in 0..<UInt64(count) {
            let e = entriesLBA * sectorSize + i * entrySize
            let entry = try r.bytes(at: e, count: 128)
            guard entry.count == 128, entry.prefix(16).contains(where: { $0 != 0 }) else { continue }
            let first = entry.le64(32), last = entry.le64(40)
            guard last >= first else { continue }
            let nameUnits = stride(from: 56, to: 128, by: 2).map { entry.le16($0) }.prefix { $0 != 0 }
            out.append(VolumeLocation(offset: first * sectorSize, length: (last - first + 1) * sectorSize,
                                      name: String(decoding: nameUnits, as: UTF16.self)))
        }
        return out
    }

    static func mbr(_ r: PagedReader) throws -> [VolumeLocation]? {
        let mbr = try r.bytes(at: 0, count: 512)
        guard mbr.count == 512, mbr[510] == 0x55, mbr[511] == 0xAA else { return nil }
        var out: [VolumeLocation] = []
        for i in 0..<4 {
            let e = 446 + i * 16
            let type = mbr[e + 4]
            let start = UInt64(mbr.le32(e + 8)), count = UInt64(mbr.le32(e + 12))
            guard type != 0, count > 0 else { continue }
            if type == 0xEE { return nil }  // protective MBR: it's GPT
            if [0x05, 0x0F, 0x85].contains(type) {
                out += try extended(r, base: start)
            } else {
                out.append(VolumeLocation(offset: start * 512, length: count * 512))
            }
        }
        return out
    }

    /// Logical partitions: a chain of EBRs, each holding one partition and a link to the next.
    private static func extended(_ r: PagedReader, base: UInt64) throws -> [VolumeLocation] {
        var out: [VolumeLocation] = []
        var ebr = base
        var seen = Set<UInt64>()
        while seen.insert(ebr).inserted, seen.count <= 128 {
            let s = try r.bytes(at: ebr * 512, count: 512)
            guard s.count == 512, s[510] == 0x55, s[511] == 0xAA else { break }
            let start = UInt64(s.le32(446 + 8)), count = UInt64(s.le32(446 + 12))
            if count > 0 { out.append(VolumeLocation(offset: (ebr + start) * 512, length: count * 512)) }
            let next = UInt64(s.le32(462 + 8))
            guard next != 0 else { break }
            ebr = base + next
        }
        return out
    }
}

// MARK: - Timestamps

enum DOSTime {
    /// FAT/exFAT date and time (2-second resolution, local time unless `utcOffsetMinutes` is given).
    static func date(date d: UInt16, time t: UInt16, centiseconds: UInt8 = 0, utcOffsetMinutes: Int? = nil) -> Date? {
        guard d != 0 else { return nil }
        var c = DateComponents()
        c.year = 1980 + Int(d >> 9)
        c.month = Int((d >> 5) & 0x0F)
        c.day = Int(d & 0x1F)
        c.hour = Int(t >> 11)
        c.minute = Int((t >> 5) & 0x3F)
        c.second = Int(t & 0x1F) * 2 + Int(centiseconds) / 100
        c.nanosecond = Int(centiseconds % 100) * 10_000_000
        guard (1...12).contains(c.month!), (1...31).contains(c.day!), c.hour! < 24, c.minute! < 60 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        if let offset = utcOffsetMinutes, let tz = TimeZone(secondsFromGMT: offset * 60) { cal.timeZone = tz }
        return cal.date(from: c)
    }
}
