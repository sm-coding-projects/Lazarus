import Foundation
import LazarusCore

/// Readers are shared with the filesystem parsers; carvers keep their historical name for it.
public typealias CarveReader = PagedReader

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
