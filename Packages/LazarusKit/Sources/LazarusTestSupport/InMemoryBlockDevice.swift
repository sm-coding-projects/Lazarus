import DiskAccess
import Foundation

/// A `BlockDevice` over bytes in memory, for unit tests.
public final class InMemoryBlockDevice: BlockDevice, @unchecked Sendable {
    public let bytes: Data
    public let blockSize: Int
    public var size: UInt64 { UInt64(bytes.count) }

    public init(_ bytes: Data, blockSize: Int = 512) {
        self.bytes = bytes
        self.blockSize = blockSize
    }

    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset <= size else { throw BlockDeviceError.offsetOutOfRange }
        let start = Int(offset), end = min(bytes.count, start + count)
        return bytes.subdata(in: start..<end)
    }
}
