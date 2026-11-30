import Foundation
import SQLite3
import Testing
@testable import LazarusCore

@Suite("Result store")
struct ResultStoreTests {
    private func tempURL(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-\(name).lazarusscan")
    }

    private func record() -> ScanRecord {
        ScanRecord(mode: .quick,
                   source: SourceIdentity(displayName: "SanDisk Cruzer", model: "Cruzer", bsdName: "disk7",
                                          targetDescription: "Entire drive", size: 16 << 30, blockSize: 512, headerSHA256: "ab"),
                   appVersion: "0.1.0", startedAt: Date(timeIntervalSince1970: 1_700_000_000), totalBytes: 16 << 30)
    }

    private func item(_ name: String, format: String, size: UInt64, modified: TimeInterval? = nil,
                      confidence: Confidence = .high, origin: ItemOrigin = .filesystem, path: String? = nil) -> RecoverableItem {
        RecoverableItem(name: name, path: path, format: format, size: size,
                        extents: [Extent(offset: size * 7, length: size), Extent(offset: 1 << 40, length: 3)],
                        modified: modified.map(Date.init(timeIntervalSince1970:)),
                        origin: origin, confidence: confidence)
    }

    private func populated() throws -> ResultStore {
        let store = try ResultStore.create(at: tempURL(), record: record())
        try store.insert([
            item("IMG_0001.JPG", format: "jpeg", size: 3_000_000, modified: 1_000, path: "DCIM/100CANON"),
            item("IMG_0002.CR3", format: "cr3", size: 25_000_000, modified: 2_000, path: "DCIM/100CANON"),
            item("Report.pdf", format: "pdf", size: 120_000, modified: 3_000, confidence: .medium, path: "Documents"),
            item("Budget 100%_final.xlsx", format: "xlsx", size: 9_000, modified: 4_000, path: "Documents"),
            item("clip.mov", format: "mov", size: 80_000_000, confidence: .low, origin: .carved),
            item("JPEG 000042.jpg", format: "jpeg", size: 1_500_000, confidence: .low, origin: .carved),
        ])
        return store
    }

    @Test func roundTripsItemsAndExtentsExactly() throws {
        let store = try populated()
        let all = try store.items(ItemQuery(sort: .name))
        #expect(all.count == 6)
        let cr3 = try #require(all.first { $0.item.name == "IMG_0002.CR3" })
        #expect(cr3.item == item("IMG_0002.CR3", format: "cr3", size: 25_000_000, modified: 2_000, path: "DCIM/100CANON"))
        #expect(cr3.item.extents.last == Extent(offset: 1 << 40, length: 3), "64-bit offsets survive")
        #expect(cr3.item.category == .raw)
    }

    @Test func filtersByCategorySearchDateConfidenceAndOrigin() throws {
        let store = try populated()
        #expect(try store.count(ItemQuery(categories: [.photo])) == 2)
        #expect(try store.count(ItemQuery(categories: [.photo, .raw])) == 3)
        #expect(try store.count(ItemQuery(categories: [])) == 0)
        #expect(try store.count(ItemQuery(search: "img_")) == 2, "case-insensitive")
        #expect(try store.count(ItemQuery(search: "documents")) == 2, "matches path too")
        #expect(try store.count(ItemQuery(search: "100%")) == 1, "LIKE wildcards are escaped")
        #expect(try store.count(ItemQuery(search: "_")) == 3, "underscore is literal")
        #expect(try store.count(ItemQuery(modifiedFrom: Date(timeIntervalSince1970: 2_000),
                                          modifiedTo: Date(timeIntervalSince1970: 3_000))) == 2)
        #expect(try store.count(ItemQuery(minimumConfidence: .medium)) == 4)
        #expect(try store.count(ItemQuery(origin: .carved)) == 2)
        #expect(try store.countsByCategory() == [.photo: 2, .raw: 1, .document: 2, .video: 1])
    }

    @Test func sortsAndPaginates() throws {
        let store = try populated()
        let bySizeDesc = try store.items(ItemQuery(sort: .size, ascending: false)).map(\.item.name)
        #expect(bySizeDesc.first == "clip.mov")
        #expect(bySizeDesc.last == "Budget 100%_final.xlsx")

        let pages = try (0..<3).flatMap { try store.items(ItemQuery(sort: .name), offset: $0 * 2, limit: 2) }
        #expect(pages.map(\.item.name) == (try store.items(ItemQuery(sort: .name))).map(\.item.name))
        #expect(Set(pages.map(\.id)).count == 6)
    }

    @Test func saveCreatesStandaloneFileThatReopens() throws {
        let store = try populated()
        try store.recordUnreadable(Extent(offset: 4096, length: 512))
        try store.updateRecord { $0.status = .completed; $0.bytesScanned = 42 }

        let saved = tempURL("saved-\(UUID())")
        try store.save(to: saved)
        try store.save(to: saved)  // overwriting an existing file works too
        #expect(!FileManager.default.fileExists(atPath: saved.path + "-wal"), "no WAL sidecar on the saved copy")

        let reopened = try ResultStore.open(at: saved, readOnly: true)
        #expect(reopened.record == store.record)
        #expect(try reopened.count() == 6)
        #expect(try reopened.unreadableRanges() == [Extent(offset: 4096, length: 512)])
        #expect(throws: (any Error).self) { try reopened.insert([item("x", format: "jpeg", size: 1)]) }
    }

    @Test func recordUpdatesPersist() throws {
        let url = tempURL()
        let store = try ResultStore.create(at: url, record: record())
        try store.updateRecord { $0.status = .disconnected; $0.errorMessage = "gone" }
        store.close()
        let again = try ResultStore.open(at: url)
        #expect(again.record.status == .disconnected)
        #expect(again.record.errorMessage == "gone")
        #expect(again.record.source.displayName == "SanDisk Cruzer")
    }

    @Test func rejectsFilesThatAreNotScans() throws {
        let text = tempURL("text-\(UUID())")
        try Data("hello".utf8).write(to: text)
        #expect(throws: ResultStoreError.notAScanFile) { try ResultStore.open(at: text) }

        // A valid SQLite database that isn't ours.
        let other = tempURL("other-\(UUID())")
        let db = try ResultStore.openDatabase(other, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try ResultStore.exec(db, "CREATE TABLE t(x); PRAGMA user_version = 1;")
        sqlite3_close(db)
        #expect(throws: ResultStoreError.notAScanFile) { try ResultStore.open(at: other) }
    }

    @Test func rejectsNewerFormatVersions() throws {
        let url = tempURL()
        let store = try ResultStore.create(at: url, record: record())
        store.close()
        let db = try ResultStore.openDatabase(url, flags: SQLITE_OPEN_READWRITE)
        try ResultStore.exec(db, "PRAGMA user_version = 99")
        sqlite3_close(db)
        #expect(throws: ResultStoreError.unsupportedVersion(99)) { try ResultStore.open(at: url) }
    }

    @Test func folderFilterMatchesSubfoldersButNotLookalikes() throws {
        let store = try ResultStore.create(at: tempURL(), record: record())
        try store.insert([
            item("a.jpg", format: "jpeg", size: 1, path: "DCIM"),
            item("b.jpg", format: "jpeg", size: 2, path: "DCIM/100CANON"),
            item("c.jpg", format: "jpeg", size: 3, path: "DCIM_backup"),   // lookalike prefix
            item("d.jpg", format: "jpeg", size: 4, path: "My_Docs"),       // underscore in folder name
            item("e.jpg", format: "jpeg", size: 5, path: "MyXDocs"),       // would match an unescaped "_"
        ])
        #expect(try store.items(ItemQuery(folder: "DCIM")).map(\.item.name).sorted() == ["a.jpg", "b.jpg"])
        #expect(try store.count(ItemQuery(folder: "DCIM/100CANON")) == 1)
        #expect(try store.items(ItemQuery(folder: "My_Docs")).map(\.item.name) == ["d.jpg"])
        #expect(try store.totalSize(ItemQuery(folder: "DCIM")) == 3)
        #expect(try store.folders().map(\.path) == ["DCIM", "DCIM/100CANON", "DCIM_backup", "MyXDocs", "My_Docs"])
    }

    @Test func keysetPagingVisitsEveryMatchOnceAndIdsLookup() throws {
        let store = try populated()
        var seen: [Int64] = []
        var last: Int64 = 0
        while case let page = try store.items(ItemQuery(categories: [.photo, .document]), afterID: last, limit: 1), let tail = page.last {
            seen += page.map(\.id)
            last = tail.id
        }
        #expect(seen.count == 4)
        #expect(seen == seen.sorted())
        #expect(try store.items(ids: Array(seen.reversed())).map(\.id) == seen)
        #expect(try store.items(ids: []).isEmpty)
    }

    @Test func handlesManyItemsInBatches() throws {
        let store = try ResultStore.create(at: tempURL(), record: record())
        for batch in 0..<20 {
            try store.insert((0..<500).map { i in
                item("JPEG \(batch * 500 + i).jpg", format: "jpeg", size: UInt64(i), origin: .carved)
            })
        }
        #expect(try store.count() == 10_000)
        #expect(try store.items(ItemQuery(sort: .size, ascending: false), limit: 1).first?.item.size == 499)
    }
}
