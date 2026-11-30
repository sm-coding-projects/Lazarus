import DiskAccess
import Foundation
import LazarusCore

/// Quick scan: finds the volumes on the target (via GPT/MBR, or the target itself), identifies each
/// filesystem, and lists deleted files from its metadata, with their original names and folders.
///
/// Supported: exFAT and FAT12/16/32. Volumes with other filesystems are skipped; deep scan still
/// works on them.
public struct QuickScanner: DeviceScanner {
    public let phaseName = "Reading filesystem metadata"
    static let unitsPerVolume: UInt64 = 1000

    public init() {}

    public func workUnits(for device: BlockDevice) -> UInt64 { Self.unitsPerVolume }

    public func scan(_ context: ScanContext) async throws {
        let device = context.device
        let reader = PagedReader(size: device.size) { try context.read(at: $0, count: $1) }
        let volumes = try PartitionTable.volumes(reader, blockSize: device.blockSize)
        let supported = try volumes.compactMap { v -> (VolumeLocation, DetectedFilesystem)? in
            let fs = try Probe.detect(reader, at: v.offset)
            return fs.isSupported ? (v, fs) : nil
        }

        // Spread this phase's work units over the supported volumes.
        var reported: UInt64 = 0
        let share = supported.isEmpty ? 0 : Self.unitsPerVolume / UInt64(supported.count)
        for (index, (volume, fs)) in supported.enumerated() {
            let floor = share * UInt64(index)
            // Buffer the volume's items so conflicts between them can be resolved before reporting.
            var found: [RecoverableItem] = []
            let sink = ParseSink(
                emit: { found.append($0) },
                checkpoint: { try await context.checkpoint() },
                progress: { fraction in
                    let target = floor + UInt64(Double(share) * min(1, max(0, fraction)))
                    if target > reported {
                        context.advance(by: target - reported)
                        reported = target
                    }
                }
            )
            switch fs {
            case .exFAT:
                try await ExFATParser(reader: reader, base: volume.offset)?.enumerateDeleted(sink)
            case .fat12, .fat16, .fat32:
                try await FATParser(reader: reader, base: volume.offset)?.enumerateDeleted(sink)
            default:
                break
            }
            for item in OverlapResolver.resolve(found) { try context.report(item) }
        }
        if reported < Self.unitsPerVolume { context.advance(by: Self.unitsPerVolume - reported) }
    }

    /// The filesystems quick scan would find on `device`, for showing what's supported.
    public static func detectVolumes(on device: BlockDevice) throws -> [(offset: UInt64, filesystem: DetectedFilesystem)] {
        let reader = PagedReader(size: device.size) { try device.read(at: $0, count: $1) }
        return try PartitionTable.volumes(reader, blockSize: device.blockSize).map { ($0.offset, try Probe.detect(reader, at: $0.offset)) }
    }
}
