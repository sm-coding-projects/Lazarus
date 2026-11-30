import CarvingEngine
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

/// Which scanners each mode runs. Quick scan gets the filesystem parsers in milestone 7.
enum ScanPlan {
    static func scanners(for mode: ScanMode) -> [DeviceScanner] {
        switch mode {
        case .deep: [SequentialPass(phaseName: "Searching for files") { [SignatureCarver()] }]
        case .quick: []
        }
    }

    static func isAvailable(_ mode: ScanMode) -> Bool { !scanners(for: mode).isEmpty }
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

    /// Results of the current or opened scan.
    private(set) var store: ResultStore?
    private var session: ScanSession?
    /// The device the results came from, kept open for previews and recovery.
    private var sourceDevice: BlockDevice?
    private var sourceBSDName: String?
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
                self.sourceDevice = device
                self.sourceBSDName = bsd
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
        sourceDevice = nil
        sourceBSDName = nil
        store = opened
        isWorkingFile = false
        hasUnsavedResults = false
        driveName = opened.record.source.displayName
        targetDescription = opened.record.source.targetDescription
        mode = opened.record.mode
        progress = nil
        state = .finished(try Self.summary(of: opened))
    }

    // MARK: Recovery source

    struct RecoverySource {
        let device: BlockDevice
        /// Physical disk the device lives on, for the same-drive destination check.
        let physicalRoot: String?
        let bsdName: String
    }

    enum SourceLookupError: LocalizedError {
        /// No attached drive matches the scan.
        case notFound(name: String, size: UInt64)
        /// A drive of the right size is attached, but its contents changed since the scan.
        case changed(bsdName: String, name: String)

        var errorDescription: String? {
            switch self {
            case .notFound(let name, let size):
                "Connect the drive this scan was made from (“\(name)”, \(size.byteString)) to preview or recover its files."
            case .changed(_, let name):
                "“\(name)” is connected, but its contents have changed since the scan, so recovered files may not match the results."
            }
        }
    }

    /// The device to preview or recover from. For a scan opened from a file, this finds the drive it
    /// was made from among the attached drives, matched by size and fingerprint.
    func recoverySource(catalog: DriveCatalog?, client: HelperClient = .shared) async throws -> RecoverySource {
        if let device = sourceDevice, let bsd = sourceBSDName {
            return RecoverySource(device: device, physicalRoot: IORegistryInspector.physicalRoot(ofBSDName: bsd), bsdName: bsd)
        }
        guard let record = store?.record else { throw SourceLookupError.notFound(name: driveName, size: 0) }
        let source = record.source

        var candidates: [String] = source.bsdName.map { [$0] } ?? []
        for drive in catalog?.drives ?? [] where !drive.isBootDisk {
            if drive.capacity == source.size { candidates.append(drive.bsdName) }
            for v in drive.allVolumes where v.size == source.size { candidates.append(v.bsdName) }
        }
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0).inserted }

        var sameSize: String?
        for bsd in candidates {
            guard let device = try? await client.openDevice(bsdName: bsd), device.size == source.size else { continue }
            sameSize = sameSize ?? bsd
            if (try? await Task.detached { try source.matches(device) }.value) == true {
                adopt(device, bsd: bsd)
                return RecoverySource(device: device, physicalRoot: IORegistryInspector.physicalRoot(ofBSDName: bsd), bsdName: bsd)
            }
        }
        if let sameSize { throw SourceLookupError.changed(bsdName: sameSize, name: source.displayName) }
        throw SourceLookupError.notFound(name: source.displayName, size: source.size)
    }

    /// Uses `bsdName` as the source even though its fingerprint no longer matches (after the user
    /// confirmed).
    func forceRecoverySource(bsdName: String, client: HelperClient = .shared) async throws -> RecoverySource {
        let device = try await client.openDevice(bsdName: bsdName)
        adopt(device, bsd: bsdName)
        return RecoverySource(device: device, physicalRoot: IORegistryInspector.physicalRoot(ofBSDName: bsdName), bsdName: bsdName)
    }

    private func adopt(_ device: BlockDevice, bsd: String) {
        sourceDevice = device
        sourceBSDName = bsd
    }

    /// Leaves the scan screen. Deletes the working file; save first to keep the results.
    func close() {
        guard !isRunning else { return }
        sourceDevice = nil
        sourceBSDName = nil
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
