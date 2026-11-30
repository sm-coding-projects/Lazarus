import DiskAccess
import Foundation

public enum ScanError: Error, Equatable {
    /// The drive was removed (or stopped responding and vanished) mid-scan.
    case deviceDisconnected
}

/// One pass over the scan target: a filesystem parser (quick scan) or the sequential carving pass
/// (deep scan). Scanners only read through `ScanContext`, which handles bad sectors, progress,
/// pausing and result storage for them.
public protocol DeviceScanner: Sendable {
    /// Shown in the progress UI, e.g. "Reading drive" or "Reading exFAT metadata".
    var phaseName: String { get }
    /// How many bytes of work this scanner will report through `context.advance(by:)`. Used to
    /// weight overall progress when a scan has several phases.
    func workUnits(for device: BlockDevice) -> UInt64
    func scan(_ context: ScanContext) async throws
}

// MARK: - Context

/// The scanner's view of a running scan. Thread-safe.
public final class ScanContext: @unchecked Sendable {
    public let device: BlockDevice

    private let store: ResultStore
    private let gate: PauseGate
    private let isDevicePresent: @Sendable () -> Bool
    private let sink: @Sendable (ScanProgress) -> Void
    private let totalWork: UInt64

    private let lock = NSLock()
    private var phase = ""
    private var processed: UInt64 = 0
    private var itemsFound = 0
    private var pendingItems: [RecoverableItem] = []
    private var unreadableTotal: UInt64 = 0
    private var pendingUnreadable: Extent?
    private var consecutiveBadSectors = 0
    private var clock = ActiveClock()
    private var paused = false
    private var estimator = ThroughputEstimator()
    private var lastEmit: TimeInterval = -1
    private var lastFlush: TimeInterval = 0

    /// Items are written to SQLite in batches of this size, or at least every `flushInterval`.
    static let batchSize = 256
    static let flushInterval: TimeInterval = 0.5
    static let emitInterval: TimeInterval = 0.1

    init(device: BlockDevice, store: ResultStore, gate: PauseGate, totalWork: UInt64,
         isDevicePresent: @escaping @Sendable () -> Bool, sink: @escaping @Sendable (ScanProgress) -> Void) {
        self.device = device
        self.store = store
        self.gate = gate
        self.totalWork = totalWork
        self.isDevicePresent = isDevicePresent
        self.sink = sink
    }

    // MARK: For scanners

    /// Call between units of work (e.g. every chunk). Throws `CancellationError` if the scan was
    /// cancelled, and suspends while it's paused.
    public func checkpoint() async throws {
        try Task.checkCancellation()
        await gate.waitWhilePaused()
        try Task.checkCancellation()
        let now = lock.withLock { clock.elapsed }
        if now - lock.withLock({ lastFlush }) >= Self.flushInterval { try flushItems() }
    }

    /// Reports finished work, in the same units as `DeviceScanner.workUnits`.
    public func advance(by bytes: UInt64) {
        let snapshot: ScanProgress? = lock.withLock {
            processed += bytes
            return dueSnapshotLocked()
        }
        if let snapshot { sink(snapshot) }
    }

    /// Records a found item. Items are buffered and written in batches.
    public func report(_ item: RecoverableItem) throws {
        let shouldFlush = lock.withLock {
            pendingItems.append(item)
            itemsFound += 1
            return pendingItems.count >= Self.batchSize
        }
        if shouldFlush { try flushItems() }
    }

    /// Reads from the device, working around bad sectors: when a read fails with an I/O error, the
    /// range is re-read one sector at a time, unreadable sectors come back as zeros, and they're
    /// recorded in the result file. Throws `ScanError.deviceDisconnected` if the drive is gone.
    public func read(at offset: UInt64, count: Int) throws -> Data {
        do {
            let data = try device.read(at: offset, count: count)
            lock.withLock { consecutiveBadSectors = 0 }
            return data
        } catch BlockDeviceError.deviceGone {
            throw ScanError.deviceDisconnected
        } catch BlockDeviceError.ioError {
            guard isDevicePresent() else { throw ScanError.deviceDisconnected }
            return try readSectorBySector(at: offset, count: count)
        }
    }

    // MARK: For the session

    func beginPhase(_ name: String) {
        let snapshot = lock.withLock {
            phase = name
            return snapshotLocked()
        }
        sink(snapshot)
    }

    func setPaused(_ isPaused: Bool) {
        let snapshot = lock.withLock {
            paused = isPaused
            if isPaused { clock.stop() } else { clock.start() }
            return snapshotLocked()
        }
        sink(snapshot)
    }

    /// Flushes buffered items and unreadable ranges. Safe to call after cancellation.
    func finish() throws -> ScanProgress {
        try flushItems()
        let pending = lock.withLock { () -> Extent? in
            defer { pendingUnreadable = nil }
            return pendingUnreadable
        }
        if let pending { try store.recordUnreadable(pending) }
        return lock.withLock {
            clock.stop()
            return snapshotLocked()
        }
    }

    var bytesProcessed: UInt64 { lock.withLock { processed } }
    var unreadableBytes: UInt64 { lock.withLock { unreadableTotal } }

    // MARK: Internals

    private func flushItems() throws {
        let batch: [RecoverableItem] = lock.withLock {
            defer { pendingItems.removeAll(keepingCapacity: true); lastFlush = clock.elapsed }
            return pendingItems
        }
        try store.insert(batch)
    }

    private func readSectorBySector(at offset: UInt64, count: Int) throws -> Data {
        let bs = UInt64(device.blockSize)
        let end = min(offset + UInt64(count), device.size)
        var out = Data(capacity: Int(end - offset))
        var o = offset
        while o < end {
            let next = min((o / bs + 1) * bs, end)
            let length = Int(next - o)
            do {
                out.append(try device.read(at: o, count: length))
                lock.withLock { consecutiveBadSectors = 0 }
            } catch BlockDeviceError.deviceGone {
                throw ScanError.deviceDisconnected
            } catch BlockDeviceError.ioError {
                out.append(Data(count: length))
                try markUnreadable(Extent(offset: o, length: UInt64(length)))
                // A drive that was just yanked can return EIO for a while before it disappears.
                let streak = lock.withLock { consecutiveBadSectors += 1; return consecutiveBadSectors }
                if streak.isMultiple(of: 64), !isDevicePresent() { throw ScanError.deviceDisconnected }
            }
            o = next
        }
        return out
    }

    /// Coalesces adjacent bad sectors into one range before storing it.
    private func markUnreadable(_ extent: Extent) throws {
        let completed: Extent? = lock.withLock {
            unreadableTotal += extent.length
            if var current = pendingUnreadable, current.end == extent.offset {
                current.length += extent.length
                pendingUnreadable = current
                return nil
            }
            defer { pendingUnreadable = extent }
            return pendingUnreadable
        }
        if let completed { try store.recordUnreadable(completed) }
    }

    private func dueSnapshotLocked() -> ScanProgress? {
        let now = clock.elapsed
        guard now - lastEmit >= Self.emitInterval else { return nil }
        return snapshotLocked()
    }

    private func snapshotLocked() -> ScanProgress {
        let now = clock.elapsed
        lastEmit = now
        estimator.record(bytes: processed, at: now)
        return ScanProgress(
            phase: phase,
            bytesProcessed: processed,
            totalBytes: totalWork,
            itemsFound: itemsFound,
            unreadableBytes: unreadableTotal,
            activeTime: now,
            bytesPerSecond: estimator.bytesPerSecond,
            estimatedRemaining: paused ? nil : estimator.estimatedRemaining(bytesLeft: totalWork &- min(processed, totalWork), at: now),
            isPaused: paused
        )
    }
}

// MARK: - Session

/// Runs a list of scanners over one device and stores what they find.
///
/// ```swift
/// let session = ScanSession(device: device, scanners: [pass], store: store)
/// let task = Task { await session.run() }
/// for await p in session.progress { … }      // ~10 updates a second
/// await session.pause(); await session.resume()
/// task.cancel()                               // partial results are kept
/// ```
public final class ScanSession: Sendable {
    public let progress: AsyncStream<ScanProgress>
    public let store: ResultStore

    private let continuation: AsyncStream<ScanProgress>.Continuation
    private let device: BlockDevice
    private let scanners: [DeviceScanner]
    private let gate = PauseGate()
    private let isDevicePresent: @Sendable () -> Bool

    public init(device: BlockDevice, scanners: [DeviceScanner], store: ResultStore,
                isDevicePresent: @escaping @Sendable () -> Bool = { true }) {
        (progress, continuation) = AsyncStream.makeStream(of: ScanProgress.self, bufferingPolicy: .bufferingNewest(1))
        self.device = device
        self.scanners = scanners
        self.store = store
        self.isDevicePresent = isDevicePresent
    }

    public func pause() async { await gate.pause() }
    public func resume() async { await gate.resume() }
    public var isPaused: Bool { get async { await gate.isPaused } }

    /// Runs every scanner in order, then records the final status in the result file. Call once.
    @discardableResult
    public func run() async -> ScanStatus {
        let continuation = self.continuation
        let context = ScanContext(
            device: device, store: store, gate: gate,
            totalWork: scanners.reduce(0) { $0 + $1.workUnits(for: device) },
            isDevicePresent: isDevicePresent,
            sink: { continuation.yield($0) }
        )
        await gate.setObserver { [weak context] paused in context?.setPaused(paused) }

        var status = ScanStatus.completed
        var message: String?
        do {
            for scanner in scanners {
                context.beginPhase(scanner.phaseName)
                try await scanner.scan(context)
            }
        } catch is CancellationError {
            status = .cancelled
        } catch ScanError.deviceDisconnected {
            status = .disconnected
            message = "The drive was disconnected during the scan."
        } catch {
            status = .failed
            message = error.localizedDescription
        }

        // Keep whatever was found, whatever the outcome.
        var final: ScanProgress?
        do {
            final = try context.finish()
        } catch {
            status = .failed
            message = message ?? "Couldn't save results: \(error.localizedDescription)"
        }
        try? store.updateRecord {
            $0.status = status
            $0.finishedAt = Date()
            $0.bytesScanned = context.bytesProcessed
            $0.unreadableBytes = context.unreadableBytes
            $0.errorMessage = message
        }
        if let final { continuation.yield(final) }
        continuation.finish()
        return status
    }
}

// MARK: - Sequential pass

/// A window of the device handed to `ChunkConsumer`s during a sequential pass.
public struct Chunk: Sendable {
    /// Bytes of the window: up to `lookbehind` bytes repeated from the previous chunk, then new data.
    public let data: Data
    /// Device offset of `data[0]`.
    public let offset: UInt64
    /// Index in `data` where new bytes start. Signatures should only be matched at positions where
    /// they couldn't have been seen in the previous chunk.
    public let freshStart: Int
    public let isLast: Bool
}

/// Something that inspects the whole device in order, e.g. a file carver.
/// Instances are stateful and used from a single task.
public protocol ChunkConsumer: AnyObject {
    /// Bytes of the previous chunk to repeat at the start of the next one, so a signature split
    /// across a chunk boundary is still seen whole.
    var lookbehind: Int { get }
    func consume(_ chunk: Chunk, context: ScanContext) throws
    func finish(context: ScanContext) throws
}

/// Reads the device front to back once, in fixed-size chunks, and feeds every consumer.
/// Memory use is one chunk plus the largest lookbehind, regardless of device size.
public struct SequentialPass: DeviceScanner {
    public let phaseName: String
    public let chunkSize: Int
    private let makeConsumers: @Sendable () -> [ChunkConsumer]

    public init(phaseName: String = "Reading drive", chunkSize: Int = 4 << 20,
                consumers: @escaping @Sendable () -> [ChunkConsumer]) {
        self.phaseName = phaseName
        self.chunkSize = chunkSize
        self.makeConsumers = consumers
    }

    public func workUnits(for device: BlockDevice) -> UInt64 { device.size }

    public func scan(_ context: ScanContext) async throws {
        let device = context.device
        let consumers = makeConsumers()
        let overlap = consumers.map(\.lookbehind).max() ?? 0
        // Keep reads aligned to the sector size so raw devices don't need re-alignment.
        let step = max(device.blockSize, chunkSize / device.blockSize * device.blockSize)

        var offset: UInt64 = 0
        var tail = Data()
        while offset < device.size {
            try await context.checkpoint()
            let count = Int(min(UInt64(step), device.size - offset))
            let fresh = try context.read(at: offset, count: count)
            let isLast = offset + UInt64(count) >= device.size
            if !consumers.isEmpty {
                let window = tail.isEmpty ? fresh : tail + fresh
                let chunk = Chunk(data: window, offset: offset - UInt64(tail.count), freshStart: tail.count, isLast: isLast)
                for consumer in consumers { try consumer.consume(chunk, context: context) }
                tail = overlap > 0 ? Data(window.suffix(overlap)) : Data()
            }
            offset += UInt64(count)
            context.advance(by: UInt64(count))
        }
        for consumer in consumers { try consumer.finish(context: context) }
    }
}
