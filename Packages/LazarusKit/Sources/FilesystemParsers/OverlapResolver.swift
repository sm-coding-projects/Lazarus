import Foundation
import LazarusCore

/// Cross-checks the deleted files found on one volume.
///
/// Free-space checks can't tell that a deleted file's clusters were *reused by another file that was
/// later deleted too*: by then the clusters are free again. But both directory entries survive and
/// both claim the same clusters, so the conflict is visible. The file written later owns the data,
/// and the earlier one has been overwritten. When the timestamps can't tell them apart (FAT's
/// modification time has 2-second resolution), both are marked as possibly damaged.
enum OverlapResolver {
    static func resolve(_ items: [RecoverableItem]) -> [RecoverableItem] {
        guard items.count > 1 else { return items }
        var out = items

        // Sweep all extents sorted by offset, finding overlapping pairs from different items.
        let extents = items.enumerated().flatMap { i, item in item.extents.map { (item: i, extent: $0) } }
            .sorted { $0.extent.offset < $1.extent.offset }
        var active: [(item: Int, end: UInt64)] = []
        var conflicts = Set<[Int]>()
        for (i, e) in extents {
            active.removeAll { $0.end <= e.offset }
            for a in active where a.item != i { conflicts.insert([min(a.item, i), max(a.item, i)]) }
            active.append((i, e.end))
        }

        for pair in conflicts {
            let (a, b) = (pair[0], pair[1])
            let ta = writeTime(items[a]), tb = writeTime(items[b])
            if let ta, let tb, abs(ta.timeIntervalSince(tb)) > 0.02 {
                let (older, newer) = ta < tb ? (a, b) : (b, a)
                out[older].confidence = .low
                out[older].note = "Its space was later used by “\(items[newer].name)”, which was also deleted. It has probably been overwritten."
            } else {
                for k in [a, b] where out[k].confidence > .medium {
                    out[k].confidence = .medium
                    out[k].note = "Shares disk space with another deleted file (“\(items[k == a ? b : a].name)”), so one of them is probably damaged."
                }
            }
        }
        return out
    }

    /// When the file's data was last written: the later of its creation and modification times.
    /// Creation times often have finer resolution.
    private static func writeTime(_ item: RecoverableItem) -> Date? {
        [item.created, item.modified].compactMap { $0 }.max()
    }
}
