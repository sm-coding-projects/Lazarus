import Foundation
import LazarusCore

/// Random-access reads for format carvers, with a small page cache.
///
/// Carvers often follow a file past the current chunk (to its end marker or a box size). Pages are
/// 64 KiB and the cache holds about 6 MiB, so following structures is cheap. The sequential pass
/// seeds the cache with each new chunk, so the common case of a file inside one chunk needs no
/// extra device reads at all.
public final class CarveReader {
    public let size: UInt64
    static let pageSize = 64 << 10
    static let maxPages = 96

    private let fetch: (UInt64, Int) throws -> Data
    private var pages: [UInt64: Data] = [:]
    private var lru: [UInt64] = []

    public init(size: UInt64, fetch: @escaping (UInt64, Int) throws -> Data) {
        self.size = size
        self.fetch = fetch
    }

    /// Adds every whole page of `data` (which starts at device offset `offset`) to the cache.
    func seed(_ data: Data, at offset: UInt64) {
        let ps = UInt64(Self.pageSize)
        var pageStart = (offset + ps - 1) / ps * ps
        while pageStart + ps <= offset + UInt64(data.count) {
            let i = data.startIndex + Int(pageStart - offset)
            insert(Data(data[i..<i + Self.pageSize]), at: pageStart)
            pageStart += ps
        }
    }

    /// The cached page containing `offset`: its start offset and bytes (shorter at the device end).
    func page(containing offset: UInt64) throws -> (start: UInt64, data: Data)? {
        guard offset < size else { return nil }
        let ps = UInt64(Self.pageSize)
        let start = offset / ps * ps
        if let data = pages[start] {
            touch(start)
            return (start, data)
        }
        let data = try fetch(start, Int(min(ps, size - start)))
        insert(data, at: start)
        return (start, data)
    }

    /// Up to `count` bytes at `offset` (fewer at the end of the device).
    public func bytes(at offset: UInt64, count: Int) throws -> Data {
        var out = Data(capacity: count)
        var o = offset
        let end = min(offset + UInt64(count), size)
        while o < end, let (start, data) = try page(containing: o) {
            let from = Int(o - start)
            let to = min(data.count, from + Int(end - o))
            guard to > from else { break }
            out.append(data[data.startIndex + from..<data.startIndex + to])
            o += UInt64(to - from)
        }
        return out
    }

    public func u8(_ offset: UInt64) throws -> UInt8? {
        guard let (start, data) = try page(containing: offset) else { return nil }
        let i = Int(offset - start)
        return i < data.count ? data[data.startIndex + i] : nil
    }

    public func u16(_ offset: UInt64, bigEndian: Bool) throws -> UInt16? {
        let b = try bytes(at: offset, count: 2)
        guard b.count == 2 else { return nil }
        let (x, y) = (UInt16(b[b.startIndex]), UInt16(b[b.startIndex + 1]))
        return bigEndian ? x << 8 | y : y << 8 | x
    }

    public func u32(_ offset: UInt64, bigEndian: Bool) throws -> UInt32? {
        let b = try bytes(at: offset, count: 4)
        guard b.count == 4 else { return nil }
        let v = b.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return bigEndian ? v : v.byteSwapped
    }

    public func u64(_ offset: UInt64, bigEndian: Bool) throws -> UInt64? {
        let b = try bytes(at: offset, count: 8)
        guard b.count == 8 else { return nil }
        let v = b.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return bigEndian ? v : v.byteSwapped
    }

    /// Offset of the first occurrence of `pattern` in `[from, limit)`, or `nil`.
    public func find(_ pattern: [UInt8], from: UInt64, limit: UInt64) throws -> UInt64? {
        guard !pattern.isEmpty else { return from }
        let limit = min(limit, size)
        var o = from
        // Overlap reads by pattern.count - 1 so a match across a page boundary isn't missed.
        while o + UInt64(pattern.count) <= limit {
            let window = try bytes(at: o, count: Int(min(UInt64(Self.pageSize), limit - o)))
            if let r = window.range(of: Data(pattern)) {
                return o + UInt64(r.lowerBound - window.startIndex)
            }
            guard window.count >= pattern.count else { return nil }
            o += UInt64(window.count - (pattern.count - 1))
        }
        return nil
    }

    private func insert(_ data: Data, at start: UInt64) {
        if pages[start] == nil {
            lru.append(start)
            if lru.count > Self.maxPages { pages.removeValue(forKey: lru.removeFirst()) }
        }
        pages[start] = data
    }

    private func touch(_ start: UInt64) {
        if let i = lru.lastIndex(of: start), i != lru.count - 1 {
            lru.remove(at: i)
            lru.append(start)
        }
    }
}

// MARK: - Shared helpers

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func update(_ crc: UInt32, _ data: Data) -> UInt32 {
        var c = crc
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for b in raw { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 { update(0xFFFF_FFFF, data) ^ 0xFFFF_FFFF }
}

/// Shannon entropy in bits per byte. Compressed data scores close to 8; text, padding and zeros
/// score much lower.
func entropy(_ histogram: [Int], total: Int) -> Double {
    guard total > 0 else { return 0 }
    var h = 0.0
    for n in histogram where n > 0 {
        let p = Double(n) / Double(total)
        h -= p * log2(p)
    }
    return h
}

extension UInt8 {
    var isPrintableASCII: Bool { (0x20...0x7E).contains(self) }
}
