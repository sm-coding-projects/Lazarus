import AppKit
import LazarusCore
import SwiftUI

@main
struct LazarusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        // A single main window: a recovery session is tied to one drive at a time.
        Window("Lazarus", id: "main") {
            RootView()
                .frame(minWidth: 820, minHeight: 520)
                .environment(appState)
                .environment(appState.helper)
                .environment(appState.scans)
                .onAppear {
                    appDelegate.openHandler = { appState.openScan($0) }
                    ScanCoordinator.pruneStaleWorkingFiles()
                }
        }
        .defaultSize(width: 1060, height: 680)
        .commands {
            ScanFileCommands(appState: appState)
            DriveCommands()
            HelperCommands(appState: appState)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the window is up. Files opened before that (e.g. double-clicked in Finder to launch
    /// the app) are queued.
    var openHandler: ((URL) -> Void)? {
        didSet {
            guard let openHandler else { return }
            pending.forEach(openHandler)
            pending.removeAll()
        }
    }
    private var pending: [URL] = []

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension == "lazarusscan" {
            if let openHandler { openHandler(url) } else { pending.append(url) }
        }
    }
}

/// Drive selection, or the scan screen while a scan is open.
struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(ScanCoordinator.self) private var scans

    var body: some View {
        Group {
            switch scans.state {
            case .finished(let summary):
                if let store = scans.store {
                    NavigationStack {
                        ResultsHost(store: store, summary: summary, scans: scans, drives: appState.drives)
                    }
                    .id(ObjectIdentifier(store))
                }
            case .idle:
                DriveSelectionView()
            default:
                NavigationStack { ScanView() }
            }
        }
        .task { await appState.drives.run() }
        .alert("Couldn't Open the Scan",
               isPresented: Binding(get: { appState.openError != nil }, set: { if !$0 { appState.openError = nil } })) {
            Button("OK") {}
        } message: {
            Text(appState.openError ?? "")
        }
    }
}

@MainActor
@Observable
final class AppState {
    let helper = HelperManager()
    let scans = ScanCoordinator()
    /// Live drive list, shared by drive selection and by recovery (to find a reopened scan's drive).
    let drives = DriveListModel()
    var showOnboarding = false
    var openError: String?

    func openScan(_ url: URL) {
        if scans.isRunning {
            openError = "Stop the current scan before opening another one."
            return
        }
        if scans.hasUnsavedResults {
            openError = "Save or close the current scan results before opening another scan."
            return
        }
        do {
            try scans.open(url)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch {
            openError = error.localizedDescription
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.lazarusScan]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a saved Lazarus scan"
        if panel.runModal() == .OK, let url = panel.url { openScan(url) }
    }
}

struct ScanFileCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Scan…") { appState.presentOpenPanel() }
                .keyboardShortcut("o")
                .disabled(appState.scans.isRunning)
        }
    }
}

enum PreferenceKey {
    static let showInternalDrives = "showInternalDrives"
    static let showDiskImages = "showDiskImages"
}

struct DriveCommands: Commands {
    @AppStorage(PreferenceKey.showInternalDrives) private var showInternal = false
    @AppStorage(PreferenceKey.showDiskImages) private var showDiskImages = false

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            Toggle("Show Internal Drives", isOn: $showInternal)
            Toggle("Show Disk Images", isOn: $showDiskImages)
            Divider()
        }
    }
}

struct HelperCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button("Disk Access Setup…") { appState.showOnboarding = true }
            Button("Uninstall Disk Access Helper") {
                Task { await appState.helper.uninstall() }
            }
        }
    }
}

/// Owns the `ResultsModel` for one result store.
private struct ResultsHost: View {
    @State private var model: ResultsModel
    let summary: ScanSummary

    init(store: ResultStore, summary: ScanSummary, scans: ScanCoordinator, drives: DriveListModel) {
        _model = State(initialValue: ResultsModel(store: store, scans: scans, catalog: { [weak drives] in drives?.catalog }))
        self.summary = summary
    }

    var body: some View {
        ResultsView(model: model, summary: summary)
    }
}
