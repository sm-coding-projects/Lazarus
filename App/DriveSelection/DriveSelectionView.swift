import DiskAccess
import SwiftUI

struct DriveSelectionView: View {
    @Environment(AppState.self) private var appState
    @Environment(HelperManager.self) private var helper
    @State private var model = DriveListModel()
    @State private var selection: Drive.ID?
    /// Set when the selected drive vanishes, so the detail pane can explain what happened.
    /// The selection itself is cleared: BSD names get reused, and a different drive that
    /// later shows up under the same name must never inherit the selection.
    @State private var disconnectedDriveName: String?

    @AppStorage(PreferenceKey.showInternalDrives) private var showInternal = false
    @AppStorage(PreferenceKey.showDiskImages) private var showDiskImages = false

    private var filter: DriveFilter {
        DriveFilter(showInternal: showInternal, showDiskImages: showDiskImages)
    }

    private var visibleDrives: [Drive] {
        model.catalog?.visibleDrives(filter) ?? []
    }

    var body: some View {
        NavigationSplitView {
            DriveSidebar(
                drives: visibleDrives,
                isLoading: model.catalog == nil,
                hiddenInternalCount: model.catalog?.hiddenCount(filter, category: .internal) ?? 0,
                hiddenImageCount: model.catalog?.hiddenCount(filter, category: .diskImage) ?? 0,
                selection: $selection,
                showInternal: $showInternal,
                showDiskImages: $showDiskImages
            )
            .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 420)
        } detail: {
            VStack(spacing: 0) {
                if !helper.isReady && helper.state != .checking {
                    HelperBanner { appState.showOnboarding = true }
                }
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.run() }
        .task {
            await helper.refresh()
            if !helper.isReady { appState.showOnboarding = true }
        }
        .sheet(isPresented: Binding(get: { appState.showOnboarding }, set: { appState.showOnboarding = $0 })) {
            OnboardingView()
        }
        .onChange(of: model.catalog) { oldCatalog, newCatalog in
            guard let id = selection, let newCatalog else { return }
            if !newCatalog.drives.contains(where: { $0.id == id }) {
                disconnectedDriveName = oldCatalog?.drives.first { $0.id == id }?.displayName ?? id
                selection = nil
            }
        }
        .onChange(of: filter) {
            if let id = selection, !visibleDrives.contains(where: { $0.id == id }) {
                selection = nil
            }
        }
        .onChange(of: selection) {
            if selection != nil { disconnectedDriveName = nil }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let id = selection, let drive = visibleDrives.first(where: { $0.id == id }) {
            DriveDetailView(drive: drive)
                .id(drive.id)  // reset per-drive state (volume selection) when switching drives
        } else if let name = disconnectedDriveName {
            ContentUnavailableView {
                Label("“\(name)” Was Disconnected", systemImage: "externaldrive.badge.xmark")
            } description: {
                Text("Reconnect the drive to continue, or choose another drive.")
            }
        } else {
            ContentUnavailableView {
                Label("Select a Drive", systemImage: "externaldrive")
            } description: {
                Text("Choose the drive that held the deleted files.")
            }
        }
    }
}

private struct HelperBanner: View {
    let setUp: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Disk access isn't set up yet. Lazarus needs its helper to scan drives.")
            Spacer()
            Button("Set Up…", action: setUp)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - Sidebar

private struct DriveSidebar: View {
    let drives: [Drive]
    let isLoading: Bool
    let hiddenInternalCount: Int
    let hiddenImageCount: Int
    @Binding var selection: Drive.ID?
    @Binding var showInternal: Bool
    @Binding var showDiskImages: Bool

    var body: some View {
        List(selection: $selection) {
            ForEach(DriveCategory.allCases, id: \.self) { category in
                let items = drives.filter { $0.category == category }
                if !items.isEmpty {
                    Section(category.title) {
                        ForEach(items) { drive in
                            DriveRow(drive: drive)
                        }
                    }
                }
            }
        }
        .overlay {
            if isLoading {
                ProgressView("Looking for drives…")
            } else if drives.isEmpty {
                emptyState
            }
        }
        .toolbar {
            ToolbarItem {
                Menu {
                    Toggle("Internal Drives", isOn: $showInternal)
                    Toggle("Disk Images", isOn: $showDiskImages)
                } label: {
                    Label("Show", systemImage: "line.3.horizontal.decrease.circle")
                }
                .help("Choose which kinds of drives to list")
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No External Drives", systemImage: "externaldrive.badge.plus")
        } description: {
            Text("Connect a USB, Thunderbolt or SD card drive. It will appear here automatically.")
        } actions: {
            if hiddenInternalCount > 0 {
                Button("Show Internal Drives") { showInternal = true }
            }
            if hiddenImageCount > 0 {
                Button("Show Disk Images") { showDiskImages = true }
            }
        }
    }
}

private struct DriveRow: View {
    let drive: Drive

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: drive.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(drive.displayName)
                    .lineLimit(1)
                Text(drive.summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if drive.trimRisk == .likely {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .help("TRIM is enabled. Deleted files may already be erased.")
                    .accessibilityLabel("TRIM warning")
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    let state = AppState()
    DriveSelectionView()
        .environment(state)
        .environment(state.helper)
        .frame(width: 1000, height: 640)
}
