import Foundation
import SQLite3

public enum ResultStoreError: Error, Equatable, LocalizedError {
    case sqlite(code: Int32, message: String)
    /// The file isn't a Lazarus scan file.
    case notAScanFile
    /// Written by a newer version of Lazarus.
    case unsupportedVersion(Int)
    case missingRecord

    public var errorDescription: String? {
        switch self {
        case .sqlite(_, let message): "Database error: \(message)"
        case .notAScanFile: "This file isn't a Lazarus scan."
        case .unsupportedVersion(let v): "This scan was saved by a newer version of Lazarus (format \(v))."
        case .missingRecord: "The scan file is damaged (no scan record)."
        }
    }
}

/// Filter and sort options for listing results.
public struct ItemQuery: Hashable, Sendable {
    public enum Sort: String, Sendable { case name, size, modified, format, confidence }

    /// Case-insensitive substring match on name or path.
    public var search: String?
    public var categories: Set<FileCategory>?
    public var modifiedFrom: Date?
    public var modifiedTo: Date?
    public var minimumConfidence: Confidence?
    public var origin: ItemOrigin?
    /// Items in this folder or any folder below it ("/"-separated, as stored in `path`).
    public var folder: String?
    public var sort: Sort
    public var ascending: Bool

    public init(search: String? = nil, categories: Set<FileCategory>? = nil, modifiedFrom: Date? = nil,
                modifiedTo: Date? = nil, minimumConfidence: Confidence? = nil, origin: ItemOrigin? = nil,
                folder: String? = nil, sort: Sort = .name, ascending: Bool = true) {
        self.search = search; self.categories = categories; self.modifiedFrom = modifiedFrom
        self.modifiedTo = modifiedTo; self.minimumConfidence = minimumConfidence; self.origin = origin
        self.folder = folder; self.sort = sort; self.ascending = ascending
    }
}

/// Scan results in a SQLite file (a `.lazarusscan`).
///
/// Items are written as they're found, so memory stays flat however many there are (a 4 TB deep
/// scan can produce millions), and the UI pages through them with queries. The working file
/// *is* the saved scan: saving just copies it (`save(to:)`).
///
/// Thread-safe: every call is serialized on an internal lock.
public final class ResultStore: @unchecked Sendable {
    public static let fileExtension = "lazarusscan"
    /// `PRAGMA application_id`: "LZRS". Lets us reject other SQLite files.
    static let applicationID: Int32 = 0x4C5A_5253
    public static let formatVersion = 1

    public let url: URL
    public let isReadOnly: Bool
    private var db: OpaquePointer?
    private let lock = NSLock()
    private var cachedRecord: ScanRecord

    // MARK: Opening

    /// Creates a new, empty scan file (replacing any file at `url`).
    public static func create(at url: URL, record: ScanRecord) throws -> ResultStore {
        try? FileManager.default.removeItem(at: url)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        let db = try openDatabase(url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        do {
            try exec(db, """
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;
                PRAGMA application_id = \(applicationID);
                PRAGMA user_version = \(formatVersion);
                CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB NOT NULL);
                CREATE TABLE items (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    path TEXT,
                    format TEXT NOT NULL,
                    category TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    created REAL,
                    modified REAL,
                    origin TEXT NOT NULL,
                    confidence INTEGER NOT NULL,
                    deleted INTEGER NOT NULL,
                    note TEXT,
                    extents BLOB NOT NULL
                );
                CREATE INDEX items_category ON items(category);
                CREATE INDEX items_name ON items(name COLLATE NOCASE);
                CREATE INDEX items_modified ON items(modified);
                CREATE INDEX items_size ON items(size);
                CREATE INDEX items_path ON items(path);
                CREATE TABLE unreadable (offset INTEGER NOT NULL, length INTEGER NOT NULL);
                """)
            let store = ResultStore(url: url, db: db, record: record, readOnly: false)
            try store.writeRecord(record)
            return store
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    /// Opens an existing scan file.
    public static func open(at url: URL, readOnly: Bool = false) throws -> ResultStore {
        let db = try openDatabase(url, flags: readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE)
        do {
            // Any non-SQLite file fails on its first read with SQLITE_NOTADB.
            let appID: Int32
            do { appID = try scalarInt(db, "PRAGMA application_id") } catch { throw ResultStoreError.notAScanFile }
            guard appID == applicationID else { throw ResultStoreError.notAScanFile }
            let version = try scalarInt(db, "PRAGMA user_version")
            guard version <= formatVersion else { throw ResultStoreError.unsupportedVersion(Int(version)) }
            let record = try readRecord(db)
            return ResultStore(url: url, db: db, record: record, readOnly: readOnly)
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    private init(url: URL, db: OpaquePointer?, record: ScanRecord, readOnly: Bool) {
        self.url = url
        self.db = db
        self.cachedRecord = record
        self.isReadOnly = readOnly
    }

    deinit { sqlite3_close(db) }

    public func close() {
        lock.withLock {
            sqlite3_close(db)
            db = nil
        }
    }

    // MARK: Record

    public var record: ScanRecord { lock.withLock { cachedRecord } }

    public func updateRecord(_ mutate: (inout ScanRecord) -> Void) throws {
        try lock.withLock {
            var r = cachedRecord
            mutate(&r)
            try writeRecordLocked(r)
            cachedRecord = r
        }
    }

    private func writeRecord(_ record: ScanRecord) throws {
        try lock.withLock { try writeRecordLocked(record) }
    }

    private func writeRecordLocked(_ record: ScanRecord) throws {
        let json = try JSONEncoder.lazarus.encode(record)
        let stmt = try Statement(db, "INSERT OR REPLACE INTO meta(key, value) VALUES ('record', ?)")
        stmt.bind(1, json)
        try stmt.run()
    }

    private static func readRecord(_ db: OpaquePointer?) throws -> ScanRecord {
        let stmt = try Statement(db, "SELECT value FROM meta WHERE key = 'record'")
        guard try stmt.step(), let data = stmt.data(0) else { throw ResultStoreError.missingRecord }
        return try JSONDecoder.lazarus.decode(ScanRecord.self, from: data)
    }

    // MARK: Writing

    /// Inserts items in one transaction.
    public func insert(_ items: [RecoverableItem]) throws {
        guard !items.isEmpty else { return }
        try lock.withLock {
            try Self.exec(db, "BEGIN")
            do {
                let stmt = try Statement(db, """
                    INSERT INTO items (name, path, format, category, size, created, modified, origin,
                                       confidence, deleted, note, extents)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                for item in items {
                    stmt.reset()
                    stmt.bind(1, item.name)
                    stmt.bind(2, item.path)
                    stmt.bind(3, item.format)
                    stmt.bind(4, item.category.rawValue)
                    stmt.bind(5, Int64(clamping: item.size))
                    stmt.bind(6, item.created?.timeIntervalSince1970)
                    stmt.bind(7, item.modified?.timeIntervalSince1970)
                    stmt.bind(8, item.origin.rawValue)
                    stmt.bind(9, Int64(item.confidence.rawValue))
                    stmt.bind(10, Int64(item.isDeleted ? 1 : 0))
                    stmt.bind(11, item.note)
                    stmt.bind(12, ExtentCoding.encode(item.extents))
                    try stmt.run()
                }
                try Self.exec(db, "COMMIT")
            } catch {
                try? Self.exec(db, "ROLLBACK")
                throw error
            }
        }
    }

    public func recordUnreadable(_ extent: Extent) throws {
        try lock.withLock {
            let stmt = try Statement(db, "INSERT INTO unreadable(offset, length) VALUES (?, ?)")
            stmt.bind(1, Int64(clamping: extent.offset))
            stmt.bind(2, Int64(clamping: extent.length))
            try stmt.run()
        }
    }

    // MARK: Reading

    public func count(_ query: ItemQuery = ItemQuery()) throws -> Int {
        try lock.withLock {
            let (clause, binds) = Self.whereClause(query)
            let stmt = try Statement(db, "SELECT COUNT(*) FROM items \(clause)")
            binds.apply(to: stmt)
            _ = try stmt.step()
            return Int(stmt.int64(0))
        }
    }

    public func items(_ query: ItemQuery = ItemQuery(), offset: Int = 0, limit: Int = 500) throws -> [StoredItem] {
        try lock.withLock {
            let (clause, binds) = Self.whereClause(query)
            let column = switch query.sort {
            case .name: "name COLLATE NOCASE"
            case .size: "size"
            case .modified: "modified"
            case .format: "format"
            case .confidence: "confidence"
            }
            let direction = query.ascending ? "ASC" : "DESC"
            let stmt = try Statement(db, "SELECT \(Self.columns) FROM items \(clause) ORDER BY \(column) \(direction), id ASC LIMIT ? OFFSET ?")
            let next = binds.apply(to: stmt)
            stmt.bind(next, Int64(limit))
            stmt.bind(next + 1, Int64(offset))
            return try Self.rows(stmt)
        }
    }

    /// Matching items with `id > afterID`, in id order. Keyset paging: stable and constant-cost per
    /// page however far in, which `OFFSET` isn't. Used to walk millions of items for recovery.
    public func items(_ query: ItemQuery, afterID: Int64, limit: Int) throws -> [StoredItem] {
        try lock.withLock {
            var (clause, binds) = Self.whereClause(query)
            clause += clause.isEmpty ? "WHERE id > ?" : " AND id > ?"
            binds.values.append(afterID)
            let stmt = try Statement(db, "SELECT \(Self.columns) FROM items \(clause) ORDER BY id ASC LIMIT ?")
            let next = binds.apply(to: stmt)
            stmt.bind(next, Int64(limit))
            return try Self.rows(stmt)
        }
    }

    public func items(ids: [Int64]) throws -> [StoredItem] {
        guard !ids.isEmpty else { return [] }
        return try lock.withLock {
            var out: [StoredItem] = []
            // Stay well under SQLite's bound-parameter limit.
            for batch in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                let stmt = try Statement(db, "SELECT \(Self.columns) FROM items WHERE id IN (\(Array(repeating: "?", count: batch.count).joined(separator: ","))) ORDER BY id")
                for (i, id) in batch.enumerated() { stmt.bind(Int32(i + 1), id) }
                out += try Self.rows(stmt)
            }
            return out
        }
    }

    /// Total size in bytes of the matching items.
    public func totalSize(_ query: ItemQuery = ItemQuery()) throws -> UInt64 {
        try lock.withLock {
            let (clause, binds) = Self.whereClause(query)
            let stmt = try Statement(db, "SELECT COALESCE(SUM(size), 0) FROM items \(clause)")
            binds.apply(to: stmt)
            _ = try stmt.step()
            return UInt64(max(0, stmt.int64(0)))
        }
    }

    /// Every distinct original folder with the number of items directly in it.
    public func folders() throws -> [(path: String, count: Int)] {
        try lock.withLock {
            let stmt = try Statement(db, "SELECT path, COUNT(*) FROM items WHERE path IS NOT NULL GROUP BY path ORDER BY path")
            var out: [(String, Int)] = []
            while try stmt.step() {
                if let p = stmt.string(0) { out.append((p, Int(stmt.int64(1)))) }
            }
            return out
        }
    }

    private static let columns = "id, name, path, format, size, created, modified, origin, confidence, deleted, note, extents"

    private static func rows(_ stmt: Statement) throws -> [StoredItem] {
        var result: [StoredItem] = []
        while try stmt.step() {
            let item = RecoverableItem(
                name: stmt.string(1) ?? "",
                path: stmt.string(2),
                format: stmt.string(3) ?? "",
                size: UInt64(max(0, stmt.int64(4))),
                extents: ExtentCoding.decode(stmt.data(11) ?? Data()),
                created: stmt.double(5).map(Date.init(timeIntervalSince1970:)),
                modified: stmt.double(6).map(Date.init(timeIntervalSince1970:)),
                origin: ItemOrigin(rawValue: stmt.string(7) ?? "") ?? .carved,
                confidence: Confidence(rawValue: Int(stmt.int64(8))) ?? .low,
                isDeleted: stmt.int64(9) != 0,
                note: stmt.string(10)
            )
            result.append(StoredItem(id: stmt.int64(0), item: item))
        }
        return result
    }

    public func countsByCategory() throws -> [FileCategory: Int] {
        try lock.withLock {
            let stmt = try Statement(db, "SELECT category, COUNT(*) FROM items GROUP BY category")
            var counts: [FileCategory: Int] = [:]
            while try stmt.step() {
                if let c = stmt.string(0).flatMap(FileCategory.init(rawValue:)) { counts[c] = Int(stmt.int64(1)) }
            }
            return counts
        }
    }

    public func unreadableRanges() throws -> [Extent] {
        try lock.withLock {
            let stmt = try Statement(db, "SELECT offset, length FROM unreadable ORDER BY offset")
            var out: [Extent] = []
            while try stmt.step() { out.append(Extent(offset: UInt64(stmt.int64(0)), length: UInt64(stmt.int64(1)))) }
            return out
        }
    }

    // MARK: Saving

    /// Writes a self-contained copy to `destination` (no WAL sidecar files), replacing any file there.
    public func save(to destination: URL) throws {
        try lock.withLock {
            let tmp = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
            let out = try Self.openDatabase(tmp, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            do {
                guard let backup = sqlite3_backup_init(out, "main", db, "main") else { throw Self.error(out) }
                let stepResult = sqlite3_backup_step(backup, -1)
                sqlite3_backup_finish(backup)
                guard stepResult == SQLITE_DONE else { throw Self.error(out) }
                // A plain rollback-journal file is a single self-contained document.
                try Self.exec(out, "PRAGMA journal_mode = DELETE")
                sqlite3_close(out)
            } catch {
                sqlite3_close(out)
                try? FileManager.default.removeItem(at: tmp)
                throw error
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: destination)
            }
        }
    }

    // MARK: - SQL helpers

    private struct Binds {
        var values: [Any?] = []

        @discardableResult
        func apply(to stmt: Statement) -> Int32 {
            var i: Int32 = 1
            for v in values {
                switch v {
                case let s as String: stmt.bind(i, s)
                case let d as Double: stmt.bind(i, d)
                case let n as Int64: stmt.bind(i, n)
                default: stmt.bind(i, nil as String?)
                }
                i += 1
            }
            return i
        }
    }

    private static func whereClause(_ q: ItemQuery) -> (String, Binds) {
        var conditions: [String] = []
        var binds = Binds()
        if let search = q.search?.trimmingCharacters(in: .whitespaces), !search.isEmpty {
            let escaped = likeEscaped(search)
            conditions.append(#"(name LIKE ? ESCAPE '\' OR path LIKE ? ESCAPE '\')"#)
            binds.values += ["%\(escaped)%", "%\(escaped)%"]
        }
        if let folder = q.folder {
            conditions.append(#"(path = ? OR path LIKE ? ESCAPE '\')"#)
            binds.values += [folder, likeEscaped(folder) + "/%"]
        }
        if let cats = q.categories {
            if cats.isEmpty { return ("WHERE 0", binds) }
            conditions.append("category IN (\(Array(repeating: "?", count: cats.count).joined(separator: ",")))")
            binds.values += cats.map(\.rawValue).sorted()
        }
        if let from = q.modifiedFrom {
            conditions.append("modified >= ?")
            binds.values.append(from.timeIntervalSince1970)
        }
        if let to = q.modifiedTo {
            conditions.append("modified <= ?")
            binds.values.append(to.timeIntervalSince1970)
        }
        if let c = q.minimumConfidence {
            conditions.append("confidence >= ?")
            binds.values.append(Int64(c.rawValue))
        }
        if let o = q.origin {
            conditions.append("origin = ?")
            binds.values.append(o.rawValue)
        }
        return (conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND "), binds)
    }

    private static func likeEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    static func openDatabase(_ url: URL, flags: Int32) throws -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, flags | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK else {
            let err = error(db, rc)
            sqlite3_close(db)
            throw err
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error(db) }
    }

    static func scalarInt(_ db: OpaquePointer?, _ sql: String) throws -> Int32 {
        let stmt = try Statement(db, sql)
        _ = try stmt.step()
        return Int32(truncatingIfNeeded: stmt.int64(0))
    }

    static func error(_ db: OpaquePointer?, _ code: Int32? = nil) -> ResultStoreError {
        let code = code ?? sqlite3_errcode(db)
        if code == SQLITE_NOTADB { return .notAScanFile }
        return .sqlite(code: code, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(code)")
    }
}

// MARK: - Statement

/// Minimal prepared-statement wrapper. Not thread-safe; used under `ResultStore.lock`.
final class Statement {
    private var stmt: OpaquePointer?
    private let db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ db: OpaquePointer?, _ sql: String) throws {
        self.db = db
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ResultStore.error(db) }
    }

    deinit { sqlite3_finalize(stmt) }

    func reset() {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
    }

    func bind(_ i: Int32, _ v: String?) {
        if let v { sqlite3_bind_text(stmt, i, v, -1, Self.transient) } else { sqlite3_bind_null(stmt, i) }
    }

    func bind(_ i: Int32, _ v: Int64) { sqlite3_bind_int64(stmt, i, v) }

    func bind(_ i: Int32, _ v: Double?) {
        if let v { sqlite3_bind_double(stmt, i, v) } else { sqlite3_bind_null(stmt, i) }
    }

    func bind(_ i: Int32, _ v: Data) {
        v.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            _ = sqlite3_bind_blob(stmt, i, raw.baseAddress, Int32(raw.count), Self.transient)
        }
    }

    /// Steps once; `true` if a row is available.
    func step() throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let rc: throw ResultStore.error(db, rc)
        }
    }

    func run() throws { _ = try step() }

    func int64(_ col: Int32) -> Int64 { sqlite3_column_int64(stmt, col) }

    func double(_ col: Int32) -> Double? {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, col)
    }

    func string(_ col: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: p)
    }

    func data(_ col: Int32) -> Data? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, col))
        guard n > 0, let p = sqlite3_column_blob(stmt, col) else { return Data() }
        return Data(bytes: p, count: n)
    }
}

/// Extents as packed little-endian (offset, length) UInt64 pairs: compact for millions of rows.
enum ExtentCoding {
    static func encode(_ extents: [Extent]) -> Data {
        var d = Data(capacity: extents.count * 16)
        for e in extents {
            withUnsafeBytes(of: e.offset.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: e.length.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    static func decode(_ data: Data) -> [Extent] {
        guard data.count % 16 == 0 else { return [] }
        return stride(from: 0, to: data.count, by: 16).map { o in
            func u64(_ at: Int) -> UInt64 {
                data[data.startIndex + at..<data.startIndex + at + 8].enumerated()
                    .reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            }
            return Extent(offset: u64(o), length: u64(o + 8))
        }
    }
}

extension JSONEncoder {
    static var lazarus: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var lazarus: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
