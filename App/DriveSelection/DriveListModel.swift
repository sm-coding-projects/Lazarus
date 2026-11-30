import DiskAccess
import Observation

/// Bridges the background `DriveWatcher` stream to SwiftUI.
@MainActor
@Observable
final class DriveListModel {
    /// `nil` until the first enumeration completes.
    private(set) var catalog: DriveCatalog?

    /// Runs until the calling task is cancelled (e.g. the view disappears).
    func run() async {
        for await catalog in DriveWatcher().catalogs() {
            self.catalog = catalog
        }
    }
}
