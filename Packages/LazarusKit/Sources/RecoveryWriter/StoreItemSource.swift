import Foundation
import LazarusCore

/// Feeds a recovery from a `ResultStore`: either every item matching a query (keyset-paged, so
/// constant memory for millions of items) or a specific set of item IDs (e.g. the user's selection).
public struct StoreItemSource: RecoveryItemSource {
    private let store: ResultStore
    private let query: ItemQuery?
    private var ids: ArraySlice<Int64>
    private var lastID: Int64 = 0
    private let batch: Int

    public init(store: ResultStore, query: ItemQuery, batch: Int = 500) {
        self.store = store
        self.query = query
        self.ids = []
        self.batch = batch
    }

    public init(store: ResultStore, ids: [Int64], batch: Int = 500) {
        self.store = store
        self.query = nil
        self.ids = ArraySlice(ids.sorted())
        self.batch = batch
    }

    public mutating func nextBatch() throws -> [RecoverableItem]? {
        if let query {
            let page = try store.items(query, afterID: lastID, limit: batch)
            guard let last = page.last else { return nil }
            lastID = last.id
            return page.map(\.item)
        }
        guard !ids.isEmpty else { return nil }
        let chunk = Array(ids.prefix(batch))
        ids = ids.dropFirst(chunk.count)
        return try store.items(ids: chunk).map(\.item)
    }
}
