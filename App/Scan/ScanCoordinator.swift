import DiskAccess
import Foundation
import LazarusCore
import Observation
import UniformTypeIdentifiers

extension UTType {
    /// `.lazarusscan`, declared in Config/Lazarus-Info.plist as `<bundle id>.scan`.
    static var lazarusScan: UTType {
        if let id = Bundle.main.bundleIdentifier, let declared = UTType("\(id).scan") { return declared }
        return UTType(filenameExtension: ResultStore.fileExtension, conformingTo: .database) ?? .database
    }
}

/// Which scanners each mode runs. This grows as the engines land:
/// deep scan gains the carvers in milestone 5, quick scan gets the filesystem parsers in milestone 7.
enum ScanPlan {
    static func scanners(for mode: ScanMode) -> [DeviceScanner] {
        switch mode {
        case .deep: [SequentialPass(phaseName: "Reading drive") { [] }]
        case .quick: []
        }
    }

    static func isAvailable(_ mode: ScanMode) -> Bool {
        #if DEBUG
        !scanners(for: mode).isEmpty
        #else
        false  // nothing user-visible to find until the carvers/parsers exist
        #endif
    }
}

/// What the scan screen shows once a scan has finished, or after opening a saved scan.
struct ScanSummary: Equatable {
    var record: ScanRecord
    var totalItems: Int
    var byCategory: [FileCategory: Int]
}

/// Owns the running scan: opens the device through the helper, creates the working result file,
/// drives `ScanSession`, and handles save/discard and opening saved scans.
@MainActor
@Observable
final class ScanCoordinator {
    enum State: Equatable {
        case idle
        case preparing(driveName: String)
        case scanning
        case finished(ScanSummary)
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var progress: ScanProgress?
    private(set) var isPaused = false
    /// Drive and target of the current or last scan, for display.
    private(set) var driveName = ""
    private(set) var targetDescription = ""
    private(set) var mode: ScanMode = .deep
    /// The working file has unsaved results (the scan wasn't opened from, or saved to, a file).
    private(set) var hasUnsavedResults = false

    private var store: ResultStore?
    private var session: ScanSession?
    private var runTask: Task<ScanStatus, Never>?
    private var driverTask: Task<Void, Never>?
    private var isWorkingFile = false

    var isActive: Bool { state != .idle }

    var isRunning: Bool {
        switch state {
        case .preparing, .scanning: true
        default: false
        }
    }

    // MARK: Scanning

    func start(drive: Drive, volume: DriveVolume?, mode: ScanMode, client: HelperClient = .shared) {
        guard !isActive else { return }
        let bsd = volume?.bsdName ?? drive.bsdName
        driveName = drive.displayName
        targetDescription = volume.map { "\($0.displayName) (\($0.bsdName))" } ?? "Entire drive (\(drive.bsdName))"
        self.mode = mode
        progress = nil
        isPaused = false
        state = .preparing(driveName: drive.displayName)

        driverTask = Task {
            do {
                let device = try await client.openDevice(bsdName: bsd)
                let fingerprint = try await Task.detached { try SourceIdentity.fingerprint(of: device) }.value
                try Task.checkCancellation()
                let identity = SourceIdentity(
                    displayName: drive.displayName, model: drive.model, bsdName: bsd,
                    targetDescription: volume?.displayName ?? "Entire drive",
                    size: device.size, blockSize: device.blockSize, headerSHA256: fingerprint
                )
                let store = try ResultStore.create(at: try Self.newWorkingURL(), record: ScanRecord(
                    mode: mode, source: identity, appVersion: Self.appVersion, totalBytes: device.size
                ))
                // The device node disappears when the drive is unplugged.
                let devicePath = "/dev/\(bsd)"
                let session = ScanSession(device: device, scanners: ScanPlan.scanners(for: mode), store: store,
                                          isDevicePresent: { FileManager.default.fileExists(atPath: devicePath) })
                self.store = store
                self.session = session
                self.isWorkingFile = true
                self.hasUnsavedResults = true
                self.state = .scanning

                let run = Task.detached { await session.run() }
                self.runTask = run
                for await p in session.progress {
                    self.progress = p
                    self.isPaused = p.isPaused
                }
                _ = await run.value
                self.state = .finished(try Self.summary(of: store))
            } catch is CancellationError {
                self.reset()
            } catch {
                self.state = .failed(error.localizedDescription)
            }
            self.session = nil
            self.runTask = nil
        }
    }

    func pause() {
        guard let session else { return }
        isPaused = true
        Task { await session.pause() }
    }

    func resume() {
        guard let session else { return }
        isPaused = false
        Task { await session.resume() }
    }

    /// Stops the scan. Results found so far are kept and shown in the summary.
    func cancel() {
        if let runTask {
            runTask.cancel()
        } else {
            driverTask?.cancel()  // still preparing
        }
    }

    // MARK: Files

    /// Writes the results to `url` (a `.lazarusscan`).
    func save(to url: URL) async throws {
        guard let store else { return }
        try await Task.detached { try store.save(to: url) }.value
        hasUnsavedResults = false
    }

    func open(_ url: URL) throws {
        guard !isRunning else { return }
        let opened = try ResultStore.open(at: url, readOnly: true)
        closeStore()
        store = opened
        isWorkingFile = false
        hasUnsavedResults = false
        driveName = opened.record.source.displayName
        targetDescription = opened.record.source.targetDescription
        mode = opened.record.mode
        progress = nil
        state = .finished(try Self.summary(of: opened))
    }

    /// Leaves the scan screen. Deletes the working file; save first to keep the results.
    func close() {
        guard !isRunning else { return }
        closeStore()
        reset()
    }

    private func closeStore() {
        guard let store else { return }
        store.close()
        if isWorkingFile {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: store.url.path + suffix) }
        }
        self.store = nil
    }

    private func reset() {
        state = .idle
        progress = nil
        isPaused = false
        hasUnsavedResults = false
    }

    // MARK: Helpers

    private static func summary(of store: ResultStore) throws -> ScanSummary {
        ScanSummary(record: store.record, totalItems: try store.count(), byCategory: try store.countsByCategory())
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Working files live in Application Support until the user saves or discards them.
    static func newWorkingURL() throws -> URL {
        let dir = try workingDirectory()
        return dir.appendingPathComponent("\(UUID().uuidString).\(ResultStore.fileExtension)")
    }

    static func workingDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Lazarus", isDirectory: true)
            .appendingPathComponent("Scans", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Removes working files left behind by a crash or force-quit more than a week ago.
    static func pruneStaleWorkingFiles(olderThan age: TimeInterval = 7 * 24 * 3600) {
        guard let dir = try? workingDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }
}
