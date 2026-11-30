import AppKit
import DiskAccess
import Foundation
import LazarusCore
import Observation
import RecoveryWriter

/// One row of the results table.
struct ResultRow: Identifiable, Hashable {
    let id: Int64
    let item: RecoverableItem

    var name: String { item.name }
    var size: UInt64 { item.size }
    var format: String { item.format }
    var modifiedSortKey: Date { item.modified ?? .distantPast }
    var confidenceSortKey: Int { item.confidence.rawValue }
    var location: String {
        switch item.origin {
        case .carved: "Found by deep scan"
        case .filesystem: item.path.map { $0.isEmpty ? "/" : $0 } ?? "Unknown folder"
        }
    }
}

/// A folder in the original-location tree, with the number of items in it and below it.
struct FolderNode: Identifiable, Hashable {
    let id: String  // full path
    let name: String
    let count: Int
    var children: [FolderNode]?
}

enum FolderFilter: Hashable {
    case all
    case deepScan
    case folder(String)
}

enum DatePreset: String, CaseIterable, Identifiable {
    case any, today, week, month, year, custom
    var id: String { rawValue }

    var title: String {
        switch self {
        case .any: "Any Date"
        case .today: "Today"
        case .week: "Last 7 Days"
        case .month: "Last 30 Days"
        case .year: "Last 12 Months"
        case .custom: "Custom Range…"
        }
    }
}

/// State of the results screen: filters, sorting, folder tree, selection, Quick Look and recovery.
/// Rows are queried from SQLite, so the table never holds more than `rowLimit` rows however big the scan.
@MainActor
@Observable
final class ResultsModel {
    static let rowLimit = 10_000

    let store: ResultStore
    private let scans: ScanCoordinator
    private let catalog: () -> DriveCatalog?

    // Filters
    var search = "" { didSet { scheduleReload() } }
    var categories: Set<FileCategory> = [] { didSet { reload() } }  // empty = all
    var datePreset: DatePreset = .any { didSet { reload() } }
    var customFrom = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date() { didSet { if datePreset == .custom { reload() } } }
    var customTo = Date() { didSet { if datePreset == .custom { reload() } } }
    var minimumConfidence: Confidence? { didSet { reload() } }
    var folder: FolderFilter = .all { didSet { reload() } }
    var sortOrder = [KeyPathComparator(\ResultRow.name)] { didSet { reload() } }

    // Results
    private(set) var rows: [ResultRow] = []
    private(set) var matchingCount = 0
    private(set) var matchingSize: UInt64 = 0
    private(set) var totalCount = 0
    private(set) var carvedCount = 0
    private(set) var folders: [FolderNode] = []
    var selection: Set<Int64> = []
    private(set) var loadError: String?

    // Quick Look and recovery
    var previewURL: URL?
    private(set) var isPreparingPreview = false
    var alert: AlertContent?
    private(set) var recovery: RecoveryState = .idle
    private var recoveryTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?

    struct AlertContent: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var confirmTitle: String?
        var onConfirm: (() -> Void)?
    }

    enum RecoveryState {
        case idle
        case preparing
        case running(RecoveryProgress)
        case finished(RecoveryOutcome, destination: URL)
    }

    init(store: ResultStore, scans: ScanCoordinator, catalog: @escaping () -> DriveCatalog?) {
        self.store = store
        self.scans = scans
        self.catalog = catalog
        reload()
        loadFolders()
    }

    // MARK: Query

    var query: ItemQuery {
        var q = ItemQuery()
        q.search = search.isEmpty ? nil : search
        q.categories = categories.isEmpty ? nil : categories
        q.minimumConfidence = minimumConfidence
        switch folder {
        case .all: break
        case .deepScan: q.origin = .carved
        case .folder(let path): q.folder = path
        }
        let now = Date(), cal = Calendar.current
        switch datePreset {
        case .any: break
        case .today: q.modifiedFrom = cal.startOfDay(for: now)
        case .week: q.modifiedFrom = cal.date(byAdding: .day, value: -7, to: now)
        case .month: q.modifiedFrom = cal.date(byAdding: .day, value: -30, to: now)
        case .year: q.modifiedFrom = cal.date(byAdding: .year, value: -1, to: now)
        case .custom:
            q.modifiedFrom = cal.startOfDay(for: min(customFrom, customTo))
            q.modifiedTo = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(customFrom, customTo)))
        }
        if let first = sortOrder.first {
            let key = first.keyPath
            q.sort = if key == \ResultRow.size as PartialKeyPath<ResultRow> { .size }
                else if key == \ResultRow.modifiedSortKey as PartialKeyPath<ResultRow> { .modified }
                else if key == \ResultRow.format as PartialKeyPath<ResultRow> { .format }
                else if key == \ResultRow.confidenceSortKey as PartialKeyPath<ResultRow> { .confidence }
                else { .name }
            q.ascending = first.order == .forward
        }
        return q
    }

    var hasActiveFilters: Bool {
        !search.isEmpty || !categories.isEmpty || datePreset != .any || minimumConfidence != nil || folder != .all
    }

    func clearFilters() {
        search = ""
        categories = []
        datePreset = .any
        minimumConfidence = nil
        folder = .all
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(200))  // debounce typing
            guard !Task.isCancelled else { return }
            reload()
        }
    }

    func reload() {
        let q = query
        do {
            rows = try store.items(q, limit: Self.rowLimit).map { ResultRow(id: $0.id, item: $0.item) }
            matchingCount = try store.count(q)
            matchingSize = try store.totalSize(q)
            totalCount = try store.count()
            carvedCount = try store.count(ItemQuery(origin: .carved))
            selection.formIntersection(rows.map(\.id))
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func loadFolders() {
        guard let flat = try? store.folders() else { return }
        folders = Self.buildTree(flat)
    }

    /// Turns flat (path, direct count) pairs into a tree whose counts include subfolders.
    static func buildTree(_ flat: [(path: String, count: Int)]) -> [FolderNode] {
        final class Builder {
            var direct = 0
            var children: [String: Builder] = [:]
            func total() -> Int { direct + children.values.reduce(0) { $0 + $1.total() } }
            func nodes(prefix: String) -> [FolderNode] {
                children.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { name in
                    let child = children[name]!
                    let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
                    let kids = child.nodes(prefix: path)
                    return FolderNode(id: path, name: name, count: child.total(), children: kids.isEmpty ? nil : kids)
                }
            }
        }
        let root = Builder()
        for (path, count) in flat {
            var node = root
            for part in path.split(separator: "/").map(String.init) {
                if node.children[part] == nil { node.children[part] = Builder() }
                node = node.children[part]!
            }
            node.direct += count
        }
        return root.nodes(prefix: "")
    }

    // MARK: Selection

    var selectedRows: [ResultRow] { rows.filter { selection.contains($0.id) } }
    var selectedSize: UInt64 { selectedRows.reduce(0) { $0 + $1.size } }

    // MARK: Quick Look

    /// Extracts the item to a temporary folder on the startup disk and shows it in Quick Look.
    func preview(_ row: ResultRow) {
        guard !isPreparingPreview else { return }
        guard row.size <= 512 << 20 else {
            alert = AlertContent(title: "Too Large to Preview",
                                 message: "“\(row.name)” is \(row.size.byteString). Recover it to open it.")
            return
        }
        isPreparingPreview = true
        let retry: () -> Void = { [weak self] in self?.preview(row) }
        Task {
            defer { isPreparingPreview = false }
            do {
                let source = try await resolveSource()
                let folder = Self.previewDirectory.appendingPathComponent("\(row.id)", isDirectory: true)
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var flat = row.item
                flat.origin = .filesystem  // flat layout: no "Deep Scan/…" subfolders in previews
                flat.path = ""
                let item = flat
                let outcome = await Task.detached {
                    var items = ArrayItemSource([item])
                    return RecoveryWriter(device: source.device, destination: folder)
                        .recover(&items, itemsTotal: 1, bytesTotal: item.size)
                }.value
                if let file = outcome.recovered.first {
                    previewURL = file.url
                } else {
                    alert = AlertContent(title: "Couldn't Preview “\(row.name)”",
                                         message: outcome.failed.first?.reason ?? "The file couldn't be read.")
                }
            } catch let error as ScanCoordinator.SourceLookupError {
                handleSourceError(error, retry: retry)
            } catch {
                alert = AlertContent(title: "Couldn't Preview “\(row.name)”", message: error.localizedDescription)
            }
        }
    }

    static var previewDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LazarusPreview", isDirectory: true)
    }

    func cleanUp() {
        recoveryTask?.cancel()
        try? FileManager.default.removeItem(at: Self.previewDirectory)
    }

    // MARK: Recovery

    /// Asks for a destination folder, checks it, then recovers the selection (or every matching
    /// item if `allMatching`).
    func recover(allMatching: Bool) {
        guard case .idle = recovery else { return }
        let ids = allMatching ? nil : Array(selection)
        let count = allMatching ? matchingCount : ids!.count
        let bytes = allMatching ? matchingSize : selectedSize
        guard count > 0 else { return }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Recover Here"
        panel.message = "Choose where to save \(count == 1 ? "1 file" : "\(count.formatted()) files") (\(bytes.byteString)). It must be on a different drive from the one you're recovering from."
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let q = query
        recovery = .preparing
        let retry: () -> Void = { [weak self] in self?.recover(allMatching: allMatching) }
        recoveryTask = Task {
            do {
                let source = try await resolveSource()
                if let problem = DestinationValidator.check(destination: destination, sourcePhysicalRoot: source.physicalRoot,
                                                            requiredBytes: bytes) {
                    recovery = .idle
                    alert = AlertContent(title: problem == .sameDriveAsSource ? "Choose a Different Drive" : "Can't Recover to This Folder",
                                         message: problem.message)
                    return
                }
                recovery = .running(RecoveryProgress(itemsDone: 0, itemsTotal: count, bytesDone: 0, bytesTotal: bytes))
                let store = self.store
                let outcome = await Task.detached {
                    var items = ids.map { StoreItemSource(store: store, ids: $0) } ?? StoreItemSource(store: store, query: q)
                    return RecoveryWriter(device: source.device, destination: destination)
                        .recover(&items, itemsTotal: count, bytesTotal: bytes) { p in
                            Task { @MainActor in
                                if case .running = self.recovery { self.recovery = .running(p) }
                            }
                        }
                }.value
                recovery = .finished(outcome, destination: destination)
            } catch let error as ScanCoordinator.SourceLookupError {
                recovery = .idle
                handleSourceError(error, retry: retry)
            } catch {
                recovery = .idle
                alert = AlertContent(title: "Couldn't Start Recovery", message: error.localizedDescription)
            }
        }
    }

    func cancelRecovery() { recoveryTask?.cancel() }

    func dismissRecovery() { recovery = .idle }

    private func resolveSource() async throws -> ScanCoordinator.RecoverySource {
        try await scans.recoverySource(catalog: catalog())
    }

    private func handleSourceError(_ error: ScanCoordinator.SourceLookupError, retry: @escaping () -> Void) {
        switch error {
        case .notFound:
            alert = AlertContent(title: "Connect the Scanned Drive", message: error.localizedDescription,
                                 confirmTitle: "Try Again", onConfirm: retry)
        case .changed(let bsd, let name):
            alert = AlertContent(title: "The Drive Has Changed", message: error.localizedDescription,
                                 confirmTitle: "Use “\(name)” Anyway") { [weak self] in
                guard let self else { return }
                Task {
                    do {
                        _ = try await self.scans.forceRecoverySource(bsdName: bsd)
                        retry()
                    } catch {
                        self.alert = AlertContent(title: "Couldn't Open the Drive", message: error.localizedDescription)
                    }
                }
            }
        }
    }
}
