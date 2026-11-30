import SwiftUI

@main
struct LazarusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        // A single main window: a recovery session is tied to one drive at a time.
        Window("Lazarus", id: "main") {
            DriveSelectionView()
                .frame(minWidth: 820, minHeight: 520)
                .environment(appState)
                .environment(appState.helper)
        }
        .defaultSize(width: 1060, height: 680)
        .commands {
            DriveCommands()
            HelperCommands(appState: appState)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
@Observable
final class AppState {
    let helper = HelperManager()
    var showOnboarding = false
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
