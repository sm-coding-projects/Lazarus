import AppKit
import LazarusCore
import QuickLook
import SwiftUI

/// Results of a finished (or reopened) scan: folder tree, filterable table, Quick Look and recovery.
struct ResultsView: View {
    @Environment(ScanCoordinator.self) private var scans
    @Bindable var model: ResultsModel
    let summary: ScanSummary
    @State private var confirmingClose = false
    @State private var saveError: String?
    @State private var showingCustomDates = false

    var body: some View {
        VStack(spacing: 0) {
            StatusBanner(summary: summary)
            if summary.totalItems == 0 {
                NoResults(record: summary.record)
            } else {
                HSplitView {
                    FolderSidebar(model: model)
                        .frame(minWidth: 180, idealWidth: 230, maxWidth: 360)
                    VStack(spacing: 0) {
                        filterBar
                        Divider()
                        ResultsTable(model: model)
                    }
                    .frame(minWidth: 480)
                }
            }
            Divider()
            bottomBar
        }
        .navigationTitle(scans.driveName)
        .navigationSubtitle(scans.targetDescription)
        .searchable(text: $model.search, placement: .toolbar, prompt: "Search names and folders")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await save() } } label: { Label("Save Scan…", systemImage: "square.and.arrow.down") }
                    .help("Save these results to reopen them later without scanning again")
            }
        }
        .quickLookPreview($model.previewURL)
        .sheet(isPresented: recoverySheetBinding) { RecoverySheet(model: model) }
        .alert(item: $model.alert) { content in
            if let confirm = content.confirmTitle, let action = content.onConfirm {
                Alert(title: Text(content.title), message: Text(content.message),
                      primaryButton: .default(Text(confirm), action: action), secondaryButton: .cancel())
            } else {
                Alert(title: Text(content.title), message: Text(content.message))
            }
        }
        .confirmationDialog("Save the scan results before closing?", isPresented: $confirmingClose) {
            Button("Save…") { Task { if await save() { close() } } }
            Button("Don't Save", role: .destructive) { close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If you don't save them, you'll need to scan the drive again to see these results.")
        }
        .alert("Couldn't Save the Scan", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: {
            Text(saveError ?? "")
        }
        .onDisappear { model.cleanUp() }
    }

    private var recoverySheetBinding: Binding<Bool> {
        Binding(get: { if case .idle = model.recovery { false } else { true } },
                set: { if !$0 { model.dismissRecovery() } })
    }

    // MARK: Filter bar

    private var filterBar: some View {
        HStack(spacing: 10) {
            Menu {
                Button("All Types") { model.categories = [] }
                Divider()
                ForEach(FileCategory.allCases, id: \.self) { c in
                    Toggle(isOn: Binding(get: { model.categories.contains(c) },
                                         set: { on in if on { model.categories.insert(c) } else { model.categories.remove(c) } })) {
                        Label(c.title, systemImage: c.symbolName)
                    }
                }
            } label: {
                Label(typeTitle, systemImage: "line.3.horizontal.decrease.circle")
            }
            .fixedSize()

            Menu {
                ForEach(DatePreset.allCases) { preset in
                    Button(preset.title) {
                        model.datePreset = preset
                        if preset == .custom { showingCustomDates = true }
                    }
                }
            } label: {
                Label(dateTitle, systemImage: "calendar")
            }
            .fixedSize()
            .help("Files without a date (most deep-scan results except photos) are hidden while a date filter is on.")
            .popover(isPresented: $showingCustomDates) {
                Form {
                    DatePicker("From", selection: $model.customFrom, displayedComponents: .date)
                    DatePicker("To", selection: $model.customTo, displayedComponents: .date)
                }
                .padding()
                .frame(width: 260)
            }

            Picker("Condition", selection: $model.minimumConfidence) {
                Text("Any Condition").tag(Confidence?.none)
                Text("Possibly Damaged or Better").tag(Confidence?.some(.medium))
                Text("Likely Intact Only").tag(Confidence?.some(.high))
            }
            .labelsHidden()
            .fixedSize()

            Spacer()
            if model.hasActiveFilters {
                Button("Clear Filters") { model.clearFilters() }
                    .buttonStyle(.link)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var typeTitle: String {
        switch model.categories.count {
        case 0: "All Types"
        case 1: model.categories.first!.title
        default: "\(model.categories.count) Types"
        }
    }

    private var dateTitle: String {
        model.datePreset == .custom
            ? "\(model.customFrom.formatted(date: .abbreviated, time: .omitted)) – \(model.customTo.formatted(date: .abbreviated, time: .omitted))"
            : model.datePreset.title
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text(countText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if model.rows.count < model.matchingCount {
                Text("Showing the first \(model.rows.count.formatted()). Narrow the search to see more.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Done") { scans.hasUnsavedResults ? (confirmingClose = true) : close() }
            if !model.selection.isEmpty {
                Button("Recover \(model.selection.count == 1 ? "1 File" : "\(model.selection.count.formatted()) Files")…") {
                    model.recover(allMatching: false)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r", modifiers: .command)
            } else {
                Button(model.hasActiveFilters ? "Recover \(model.matchingCount.formatted()) Matching…" : "Recover All…") {
                    model.recover(allMatching: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.matchingCount == 0)
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var countText: String {
        if !model.selection.isEmpty {
            return "\(model.selection.count.formatted()) of \(model.matchingCount.formatted()) selected (\(model.selectedSize.byteString))"
        }
        return "\(model.matchingCount.formatted()) \(model.matchingCount == 1 ? "file" : "files") (\(model.matchingSize.byteString))"
    }

    // MARK: Actions

    @discardableResult
    private func save() async -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.lazarusScan]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(scans.driveName) \(Date().formatted(.iso8601.year().month().day())).\(ResultStore.fileExtension)"
        panel.message = "Save these results to reopen them later without scanning again. Don't save to the drive being scanned."
        guard await panel.begin() == .OK, let url = panel.url else { return false }
        do {
            try await scans.save(to: url)
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    private func close() {
        model.cleanUp()
        scans.close()
    }
}

// MARK: - Status banner

private struct StatusBanner: View {
    let summary: ScanSummary

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline)
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer()
            Text("\(summary.record.mode == .deep ? "Deep scan" : "Quick scan") · \(summary.record.startedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var title: String {
        let n = summary.totalItems
        let found = "\(n.formatted()) \(n == 1 ? "file" : "files") found"
        switch summary.record.status {
        case .completed: return found
        case .cancelled: return "Scan stopped early: \(found)"
        case .disconnected: return "Drive disconnected: \(found)"
        case .failed: return "Scan failed: \(found)"
        case .running: return "Scan interrupted: \(found)"
        }
    }

    private var detail: String? {
        var parts: [String] = []
        switch summary.record.status {
        case .completed: break
        case .disconnected: parts.append("Reconnect the drive and scan again to search the rest.")
        case .failed: parts.append(summary.record.errorMessage ?? "Something went wrong during the scan.")
        case .cancelled, .running: parts.append("Only part of the drive was searched.")
        }
        if summary.record.unreadableBytes > 0 {
            parts.append("\(summary.record.unreadableBytes.byteString) couldn't be read (bad sectors). The drive may be failing.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var symbol: String {
        summary.record.status == .completed && summary.record.unreadableBytes == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var tint: Color {
        summary.record.status == .completed && summary.record.unreadableBytes == 0 ? .green : .orange
    }
}

private struct NoResults: View {
    let record: ScanRecord

    var body: some View {
        ContentUnavailableView {
            Label("No Recoverable Files Found", systemImage: "magnifyingglass")
        } description: {
            Text(record.mode == .deep
                 ? "Nothing recognisable was found on the drive. If it's an SSD with TRIM, deleted data has usually been erased already. Files may also have been overwritten by newer data."
                 : "Try a deep scan, which searches the whole drive for files by their contents.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Folder sidebar

private struct FolderSidebar: View {
    @Bindable var model: ResultsModel

    var body: some View {
        List(selection: $model.folder) {
            Label {
                HStack { Text("All Files"); Spacer(); count(model.totalCount) }
            } icon: { Image(systemName: "tray.full") }
                .tag(FolderFilter.all)

            if model.carvedCount > 0 {
                Label {
                    HStack { Text("Found by Deep Scan"); Spacer(); count(model.carvedCount) }
                } icon: { Image(systemName: "sparkle.magnifyingglass") }
                    .tag(FolderFilter.deepScan)
                    .help("Files found by their contents. Their original names and folders aren't known.")
            }

            if !model.folders.isEmpty {
                Section("Original Folders") {
                    OutlineGroup(model.folders, children: \.children) { node in
                        Label {
                            HStack { Text(node.name).lineLimit(1); Spacer(); count(node.count) }
                        } icon: { Image(systemName: "folder") }
                            .tag(FolderFilter.folder(node.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func count(_ n: Int) -> some View {
        Text(n.formatted()).foregroundStyle(.secondary).monospacedDigit()
    }
}

// MARK: - Table

private struct ResultsTable: View {
    @Bindable var model: ResultsModel

    var body: some View {
        Table(model.rows, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name) { row in
                Label {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: row.item.category.symbolName).foregroundStyle(.secondary)
                }
                .help(row.item.note ?? row.name)
            }
            .width(min: 160, ideal: 260)

            TableColumn("Kind", value: \.format) { row in
                Text(row.format.uppercased()).foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64)

            TableColumn("Size", value: \.size) { row in
                Text(row.size.byteString).monospacedDigit()
            }
            .width(min: 60, ideal: 80)

            TableColumn("Date", value: \.modifiedSortKey) { row in
                Text(row.item.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                    .foregroundStyle(row.item.modified == nil ? .tertiary : .primary)
            }
            .width(min: 90, ideal: 140)

            TableColumn("Original Location") { row in
                Text(row.location)
                    .foregroundStyle(row.item.origin == .carved ? .tertiary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .width(min: 100, ideal: 180)

            TableColumn("Condition", value: \.confidenceSortKey) { row in
                ConfidenceBadge(confidence: row.item.confidence, note: row.item.note)
            }
            .width(min: 110, ideal: 140)
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            if ids.count == 1, let row = model.rows.first(where: { ids.contains($0.id) }) {
                Button("Quick Look") { model.preview(row) }
            }
            if !ids.isEmpty {
                Button("Recover \(ids.count == 1 ? "File" : "\(ids.count) Files")…") {
                    model.selection = ids
                    model.recover(allMatching: false)
                }
            }
        } primaryAction: { ids in
            if let id = ids.first, let row = model.rows.first(where: { $0.id == id }) { model.preview(row) }
        }
        .onKeyPress(.space) {
            guard model.selection.count == 1, let row = model.selectedRows.first else { return .ignored }
            if model.previewURL != nil { model.previewURL = nil } else { model.preview(row) }
            return .handled
        }
        .overlay {
            if model.rows.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Files", systemImage: "line.3.horizontal.decrease.circle")
                } actions: {
                    Button("Clear Filters") { model.clearFilters() }
                }
            } else if model.isPreparingPreview {
                ProgressView("Preparing preview…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

struct ConfidenceBadge: View {
    let confidence: Confidence
    let note: String?

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .help(note ?? explanation)
        .accessibilityLabel("Condition: \(title)")
    }

    private var title: String {
        switch confidence {
        case .high: "Likely intact"
        case .medium: "May be damaged"
        case .low: "Incomplete"
        }
    }

    private var explanation: String {
        switch confidence {
        case .high: "The file's structure is complete and consistent."
        case .medium: "The file was found, but parts of it may be damaged or mixed with other data."
        case .low: "Only part of the file was found. It may not open, or may open only partly."
        }
    }

    private var symbol: String {
        switch confidence {
        case .high: "checkmark.circle.fill"
        case .medium: "exclamationmark.circle.fill"
        case .low: "circle.lefthalf.filled"
        }
    }

    private var color: Color {
        switch confidence {
        case .high: .green
        case .medium: .yellow
        case .low: .orange
        }
    }
}
