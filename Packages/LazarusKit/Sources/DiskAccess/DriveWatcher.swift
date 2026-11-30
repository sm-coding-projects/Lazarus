import DiskArbitration
import Foundation

/// Watches DiskArbitration and publishes a fresh `DriveCatalog` whenever disks appear,
/// disappear, or change (mount, rename, …).
///
/// DiskArbitration doesn't need root, so this runs in the unprivileged app. Events are coalesced:
/// plugging in a drive produces a burst of callbacks (whole disk, partitions, containers,
/// volumes, mounts), and the catalog is rebuilt once the burst settles.
public final class DriveWatcher: @unchecked Sendable {
    // All mutable state is confined to `queue`.
    private let queue = DispatchQueue(label: "lazarus.drive-watcher", qos: .userInitiated)
    private let debounce: DispatchTimeInterval
    private var session: DASession?
    private var context: Unmanaged<DriveWatcher>?
    private var disks: [String: RawDiskInfo] = [:]
    private var bootVolumeBSDName: String?
    private var pendingRebuild: DispatchWorkItem?
    private var continuation: AsyncStream<DriveCatalog>.Continuation?
    private var activeToken: UUID?

    public init(debounce: DispatchTimeInterval = .milliseconds(200)) {
        self.debounce = debounce
    }

    /// Starts watching. The stream yields the current catalog shortly after iteration begins, and
    /// again after every change. Ending iteration (e.g. cancelling the task) stops the watcher.
    ///
    /// Each call replaces any previous stream from the same watcher.
    public func catalogs() -> AsyncStream<DriveCatalog> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { [self] _ in
                // Only stop if this stream is still the active one; a newer call may have replaced it.
                queue.async { if self.activeToken == token { self.stop() } }
            }
            queue.async { self.start(continuation, token: token) }
        }
    }

    // MARK: - Lifecycle (on `queue`)

    private func start(_ newContinuation: AsyncStream<DriveCatalog>.Continuation, token: UUID) {
        stop()
        activeToken = token
        continuation = newContinuation
        bootVolumeBSDName = BootVolume.bsdName()

        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            newContinuation.finish()
            return
        }
        self.session = session

        // Retained for as long as the session is scheduled, so callbacks never see a dangling pointer.
        let context = Unmanaged.passRetained(self)
        self.context = context
        let raw = context.toOpaque()

        DARegisterDiskAppearedCallback(session, nil, { disk, ctx in
            DriveWatcher.from(ctx)?.update(disk)
        }, raw)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, ctx in
            DriveWatcher.from(ctx)?.update(disk)
        }, raw)
        DARegisterDiskDisappearedCallback(session, nil, { disk, ctx in
            DriveWatcher.from(ctx)?.remove(disk)
        }, raw)
        DASessionSetDispatchQueue(session, queue)

        // DiskArbitration replays "appeared" for every existing disk; publish once they settle,
        // and also publish if, improbably, there are none.
        scheduleRebuild()
    }

    private func stop() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        if let session {
            DASessionSetDispatchQueue(session, nil)
        }
        session = nil
        disks.removeAll()
        activeToken = nil
        continuation?.finish()
        continuation = nil
        if let context {
            self.context = nil
            // Release on a later turn so any callback already enqueued still finds us alive.
            queue.async { context.release() }
        }
    }

    // MARK: - Callbacks (on `queue`)

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> DriveWatcher? {
        guard let ctx else { return nil }
        let watcher = Unmanaged<DriveWatcher>.fromOpaque(ctx).takeUnretainedValue()
        return watcher.session == nil ? nil : watcher
    }

    private func update(_ disk: DADisk) {
        guard let description = DADiskCopyDescription(disk) as? [String: Any],
              let info = RawDiskInfo(description: description, registry: IORegistryInspector.inspect(disk)),
              !info.isNetworkVolume
        else { return }
        if disks[info.bsdName] != info {
            disks[info.bsdName] = info
            scheduleRebuild()
        }
    }

    private func remove(_ disk: DADisk) {
        guard let cName = DADiskGetBSDName(disk) else { return }
        if disks.removeValue(forKey: String(cString: cName)) != nil {
            scheduleRebuild()
        }
    }

    private func scheduleRebuild() {
        pendingRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.publish() }
        pendingRebuild = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    private func publish() {
        guard let continuation else { return }
        let catalog = DriveCatalogBuilder.build(from: Array(disks.values), bootVolumeBSDName: bootVolumeBSDName)
        continuation.yield(catalog)
    }
}
