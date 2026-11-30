import Foundation
import LazarusCore

/// What a cluster-based filesystem (FAT, exFAT) tells recovery about its clusters.
protocol ClusterVolume {
    var clusterSize: UInt64 { get }
    /// Highest valid cluster number + 1 (clusters are numbered from 2).
    var clusterLimit: UInt32 { get }
    /// Absolute device offset of a cluster.
    func offset(ofCluster c: UInt32) -> UInt64
    /// Whether the cluster is currently unallocated.
    func isFree(_ c: UInt32) throws -> Bool
}

struct DataLocation {
    var extents: [Extent]
    var confidence: Confidence
    var note: String?
}

enum ClusterRecovery {
    static let tooBigClusters: UInt64 = 1 << 26

    /// Where a deleted file's data probably is, given its first cluster and size, once its cluster
    /// chain has been freed.
    ///
    /// 1. If the clusters following the first one are all still free, the file was most likely
    ///    stored contiguously: high confidence (no other file has claimed the space).
    /// 2. Otherwise, assume the file filled the free space in order, skipping clusters now in use
    ///    (which is how FAT allocators lay files out when space is fragmented). The result is right
    ///    surprisingly often, but it's a guess: medium confidence.
    /// 3. If the first cluster itself is in use again, another file has overwritten it: low.
    static func locate(start: UInt32, size: UInt64, on v: ClusterVolume) throws -> DataLocation? {
        guard size > 0, start >= 2, start < v.clusterLimit else { return nil }
        let needed = (size + v.clusterSize - 1) / v.clusterSize
        guard needed <= tooBigClusters else { return nil }

        guard try v.isFree(start) else {
            let extents = contiguous(start: start, count: needed, size: size, on: v)
            return DataLocation(extents: extents, confidence: .low,
                                note: "Another file now uses this file's space, so it has probably been overwritten.")
        }

        var clusters: [UInt32] = []
        var c = start
        var skipped = 0
        while UInt64(clusters.count) < needed, c < v.clusterLimit {
            if try v.isFree(c) {
                clusters.append(c)
            } else {
                skipped += 1
            }
            c += 1
        }
        guard UInt64(clusters.count) == needed else {
            let extents = contiguous(start: start, count: needed, size: size, on: v)
            return DataLocation(extents: extents, confidence: .low, note: "Part of the file runs past the end of the volume.")
        }
        let extents = Self.extents(clusters, size: size, on: v)
        if skipped == 0 {
            return DataLocation(extents: extents, confidence: .high)
        }
        return DataLocation(extents: extents, confidence: .medium,
                            note: "The file was stored in pieces. It was rebuilt from the free space around it, which is usually, but not always, right.")
    }

    /// Extents for an explicit cluster list (merging runs), trimmed to `size`.
    static func extents(_ clusters: [UInt32], size: UInt64, on v: ClusterVolume) -> [Extent] {
        var out: [Extent] = []
        var remaining = size
        for c in clusters where remaining > 0 {
            let len = min(v.clusterSize, remaining)
            let off = v.offset(ofCluster: c)
            if var last = out.last, last.end == off {
                last.length += len
                out[out.count - 1] = last
            } else {
                out.append(Extent(offset: off, length: len))
            }
            remaining -= len
        }
        return out
    }

    static func contiguous(start: UInt32, count: UInt64, size: UInt64, on v: ClusterVolume) -> [Extent] {
        [Extent(offset: v.offset(ofCluster: start), length: min(size, count * v.clusterSize))]
    }
}

/// Collects found items for one volume and reports progress.
struct ParseSink {
    let emit: (RecoverableItem) throws -> Void
    let checkpoint: () async throws -> Void
    /// Fraction of this volume's metadata walked so far (0…1).
    let progress: (Double) -> Void
}

/// macOS litters non-Mac volumes with metadata files; they're not what anyone wants back.
func isMacMetadata(_ name: String) -> Bool {
    name.hasPrefix("._") || name == ".DS_Store" || name == ".metadata_never_index"
}

func joinPath(_ parent: String, _ name: String) -> String {
    parent.isEmpty ? name : "\(parent)/\(name)"
}
