import DiskAccess
import Foundation
import LazarusTestSupport
import Testing
@testable import LazarusCore

// MARK: - Test doubles

/// In-memory device with fault injection.
final class FakeDevice: BlockDevice, @unchecked Sendable {
    let bytes: Data
    let blockSize: Int
    var size: UInt64 { UInt64(bytes.count) }

    private let lock = NSLock()
    /// Sectors (by index) that fail with EIO.
    var badSectors: Set<UInt64> = []
    /// After this many bytes have been read, every read fails as if the drive was unplugged.
    var disconnectAfter: UInt64?
    var readDelay: Duration = .zero
    private(set) var bytesRead: UInt64 = 0

    init(size: Int, blockSize: Int = 512, fill: (Int) -> UInt8 = { UInt8(truncatingIfNeeded: $0 / 512) }) {
        self.bytes = Data((0..<size).map(fill))
        self.blockSize = blockSize
    }

    var isPresent: Bool { lock.withLock { disconnectAfter.map { bytesRead < $0 } ?? true } }

    func read(at offset: UInt64, count: Int) throws -> Data {
        if readDelay > .zero { Thread.sleep(forTimeInterval: Double(readDelay.components.attoseconds) / 1e18 + Double(readDelay.components.seconds)) }
        try lock.withLock {
            if let limit = disconnectAfter, bytesRead >= limit { throw BlockDeviceError.deviceGone }
            let end = min(offset + UInt64(count), size)
            let first = offset / UInt64(blockSize), last = (end - 1) / UInt64(blockSize)
            if (first...last).contains(where: badSectors.contains) {
                throw BlockDeviceError.ioError(offset: offset, errno: EIO)
            }
            bytesRead += end - offset
        }
        let end = min(Int(offset) + count, bytes.count)
        return bytes.subdata(in: Int(offset)..<end)
    }
}

/// Reports an item every time a chunk's fresh data starts with 0xAB, or for each 64 KiB boundary
/// crossed, depending on configuration. Lets tests check what the engine stores.
final class MarkerConsumer: ChunkConsumer {
    let lookbehind = 16
    var chunks: [Chunk] = []
    var finished = false

    func consume(_ chunk: Chunk, context: ScanContext) throws {
        chunks.append(chunk)
        try context.report(RecoverableItem(
            name: "chunk-\(chunk.offset + UInt64(chunk.freshStart)).bin", format: "bin",
            size: UInt64(chunk.data.count - chunk.freshStart),
            extents: [Extent(offset: chunk.offset + UInt64(chunk.freshStart), length: UInt64(chunk.data.count - chunk.freshStart))],
            origin: .carved, confidence: .low))
    }

    func finish(context: ScanContext) throws { finished = true }
}

/// Stores the consumers a pass created so tests can inspect them afterwards.
final class ConsumerBox: @unchecked Sendable {
    var consumers: [MarkerConsumer] = []
}

private func makeStore(totalBytes: UInt64 = 0) throws -> ResultStore {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-\(UUID()).lazarusscan")
    let identity = SourceIdentity(displayName: "Test", model: nil, bsdName: "disk99", targetDescription: "Entire drive",
                                  size: totalBytes, blockSize: 512, headerSHA256: "00")
    return try ResultStore.create(at: url, record: ScanRecord(mode: .deep, source: identity, appVersion: "test", totalBytes: totalBytes))
}

private func pass(chunkSize: Int, box: ConsumerBox) -> SequentialPass {
    SequentialPass(chunkSize: chunkSize) {
        let c = MarkerConsumer()
        box.consumers.append(c)
        return [c]
    }
}

// MARK: - Engine

@Suite("Scan engine")
struct ScanEngineTests {
    @Test func sequentialPassCoversDeviceOnceWithOverlap() async throws {
        let device = FakeDevice(size: 10_000 * 512 + 100)  // not a multiple of the chunk size
        let store = try makeStore(totalBytes: device.size)
        let box = ConsumerBox()
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 1 << 20, box: box)], store: store)

        let status = await session.run()
        #expect(status == .completed)

        let consumer = try #require(box.consumers.first)
        #expect(consumer.finished)
        // Fresh regions tile the device exactly, with no gaps or double counting.
        var expected: UInt64 = 0
        for (i, c) in consumer.chunks.enumerated() {
            #expect(c.offset + UInt64(c.freshStart) == expected)
            #expect(c.freshStart == (i == 0 ? 0 : 16), "lookbehind repeated from the previous chunk")
            #expect(c.data == device.bytes.subdata(in: Int(c.offset)..<Int(c.offset) + c.data.count))
            expected += UInt64(c.data.count - c.freshStart)
        }
        #expect(expected == device.size)
        #expect(consumer.chunks.last?.isLast == true)

        #expect(try store.count() == consumer.chunks.count)
        #expect(store.record.status == .completed)
        #expect(store.record.bytesScanned == device.size)
        #expect(store.record.finishedAt != nil)
    }

    @Test func progressIsMonotonicAndEndsComplete() async throws {
        let device = FakeDevice(size: 2 << 20)
        let store = try makeStore(totalBytes: device.size)
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 64 << 10, box: ConsumerBox())], store: store)

        async let status = session.run()
        var snapshots: [ScanProgress] = []
        for await p in session.progress { snapshots.append(p) }
        #expect(await status == .completed)

        let last = try #require(snapshots.last)
        #expect(last.bytesProcessed == device.size)
        #expect(last.fraction == 1)
        #expect(last.itemsFound == 32)
        #expect(last.phase == "Reading drive")
        #expect(zip(snapshots, snapshots.dropFirst()).allSatisfy { $0.bytesProcessed <= $1.bytesProcessed })
    }

    @Test func cancelKeepsPartialResults() async throws {
        let device = FakeDevice(size: 8 << 20)
        device.readDelay = .milliseconds(5)
        let store = try makeStore(totalBytes: device.size)
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 64 << 10, box: ConsumerBox())], store: store)

        let task = Task { await session.run() }
        for await p in session.progress where p.bytesProcessed >= 1 << 20 { break }
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(store.record.status == .cancelled)
        #expect(store.record.bytesScanned < device.size)
        #expect(try store.count() > 0, "items found before cancelling are saved")
    }

    @Test func pauseStopsProgressAndResumeContinues() async throws {
        let device = FakeDevice(size: 4 << 20)
        device.readDelay = .milliseconds(2)
        let store = try makeStore(totalBytes: device.size)
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 64 << 10, box: ConsumerBox())], store: store)

        let task = Task { await session.run() }
        try await Task.sleep(for: .milliseconds(40))
        await session.pause()
        try await Task.sleep(for: .milliseconds(50))  // let the in-flight chunk finish
        let atPause = device.bytesRead
        try await Task.sleep(for: .milliseconds(150))
        #expect(device.bytesRead == atPause, "no reads while paused")
        #expect(atPause < device.size)

        await session.resume()
        #expect(await task.value == .completed)
        #expect(device.bytesRead == device.size)
    }

    @Test func cancellingWhilePausedEndsTheScan() async throws {
        let device = FakeDevice(size: 4 << 20)
        device.readDelay = .milliseconds(2)
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 64 << 10, box: ConsumerBox())], store: try makeStore())
        let task = Task { await session.run() }
        try await Task.sleep(for: .milliseconds(30))
        await session.pause()
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        #expect(await task.value == .cancelled)
    }

    @Test func badSectorsAreZeroFilledRecordedAndSkipped() async throws {
        let device = FakeDevice(size: 1 << 20, fill: { _ in 0xEE })
        device.badSectors = [10, 11, 12, 500]  // two runs: 3 sectors and 1 sector
        let store = try makeStore(totalBytes: device.size)
        let box = ConsumerBox()
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 256 << 10, box: box)], store: store)

        #expect(await session.run() == .completed)
        #expect(try store.unreadableRanges() == [Extent(offset: 10 * 512, length: 3 * 512), Extent(offset: 500 * 512, length: 512)])
        #expect(store.record.unreadableBytes == 4 * 512)
        let first = try #require(box.consumers.first?.chunks.first)
        #expect(first.data[10 * 512] == 0, "bad sector reads as zeros")
        #expect(first.data[13 * 512] == 0xEE, "good sector right after is intact")
        #expect(first.data.count == 256 << 10)
    }

    @Test func disconnectEndsScanAndKeepsResults() async throws {
        let device = FakeDevice(size: 4 << 20)
        device.disconnectAfter = 1 << 20
        let store = try makeStore(totalBytes: device.size)
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 128 << 10, box: ConsumerBox())], store: store,
                                  isDevicePresent: { device.isPresent })
        #expect(await session.run() == .disconnected)
        #expect(store.record.status == .disconnected)
        #expect(store.record.errorMessage != nil)
        #expect(store.record.bytesScanned == 1 << 20)
        #expect(try store.count() == 8)
    }

    @Test func eioFromVanishedDeviceCountsAsDisconnect() async throws {
        // A yanked USB drive can report EIO instead of ENXIO; the presence check catches it.
        let device = FakeDevice(size: 1 << 20)
        device.badSectors = Set(0..<UInt64(2048))
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 64 << 10, box: ConsumerBox())], store: try makeStore(),
                                  isDevicePresent: { false })
        #expect(await session.run() == .disconnected)
    }

    @Test func multiplePhasesShareProgress() async throws {
        let device = FakeDevice(size: 1 << 20)
        let store = try makeStore(totalBytes: device.size)
        let session = ScanSession(device: device, scanners: [
            SequentialPass(phaseName: "First", chunkSize: 1 << 18) { [] },
            SequentialPass(phaseName: "Second", chunkSize: 1 << 18) { [] },
        ], store: store)
        async let status = session.run()
        var last: ScanProgress?
        var phases: [String] = []
        for await p in session.progress {
            if phases.last != p.phase { phases.append(p.phase) }
            last = p
        }
        #expect(await status == .completed)
        #expect(last?.totalBytes == 2 << 20)
        #expect(last?.bytesProcessed == 2 << 20)
        #expect(phases.first == "First" && phases.contains("Second"))
    }
}

// MARK: - Pieces

@Suite("Scan engine pieces")
struct ScanEnginePieceTests {
    @Test func estimatorWaitsForWarmUpThenEstimates() {
        var e = ThroughputEstimator(smoothing: 0.5, warmUp: 2, window: 1)
        e.record(bytes: 0, at: 0)
        e.record(bytes: 100, at: 1)
        #expect(e.bytesPerSecond == 100)
        #expect(e.estimatedRemaining(bytesLeft: 1000, at: 1) == nil, "no ETA during warm-up")
        e.record(bytes: 400, at: 2)  // 300 B/s instant → EMA 200
        #expect(e.bytesPerSecond == 200)
        #expect(e.estimatedRemaining(bytesLeft: 1000, at: 2) == 5)
        e.record(bytes: 450, at: 2.5)  // shorter than the window: ignored
        #expect(e.bytesPerSecond == 200)
    }

    @Test func pauseGateWaitsAndWakes() async {
        let gate = PauseGate()
        await gate.waitWhilePaused()  // not paused: returns immediately
        await gate.pause()
        let woke = OnceFlag()
        let waiter = Task { await gate.waitWhilePaused(); _ = woke.claim() }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(woke.claim(), "still waiting while paused")
        await gate.resume()
        await waiter.value
    }

    @Test func sourceIdentityMatchesSameContentOnly() throws {
        let a = FakeDevice(size: 3 << 20)
        let identity = SourceIdentity(displayName: "A", model: nil, bsdName: nil, targetDescription: "Entire drive",
                                      size: a.size, blockSize: 512, headerSHA256: try SourceIdentity.fingerprint(of: a))
        #expect(try identity.matches(a))
        #expect(try !identity.matches(FakeDevice(size: 3 << 20, fill: { _ in 7 })))
        #expect(try !identity.matches(FakeDevice(size: 2 << 20)))
    }
}

// MARK: - Against the generated sample images

@Suite("Scan engine on sample images", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct ScanEngineImageTests {
    @Test func sequentialPassReadsWholeImageAndSavesReopenableScan() async throws {
        let image = TestImages.url(forImage: "exfat.img")
        let device = try FileBlockDevice(imageAt: image)
        let identity = SourceIdentity(displayName: "exfat.img", model: nil, bsdName: nil, targetDescription: "Entire drive",
                                      size: device.size, blockSize: device.blockSize,
                                      headerSHA256: try SourceIdentity.fingerprint(of: device))
        let working = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-\(UUID()).lazarusscan")
        let store = try ResultStore.create(at: working, record: ScanRecord(mode: .deep, source: identity, appVersion: "test", totalBytes: device.size))
        let box = ConsumerBox()
        let session = ScanSession(device: device, scanners: [pass(chunkSize: 1 << 20, box: box)], store: store)

        #expect(await session.run() == .completed)
        let bytes = try Data(contentsOf: image)
        let chunks = try #require(box.consumers.first?.chunks)
        let reassembled = chunks.reduce(into: Data()) { $0.append($1.data.suffix(from: $1.data.startIndex + $1.freshStart)) }
        #expect(reassembled == bytes, "the pass delivers every byte of the image exactly once")

        let saved = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-saved-\(UUID()).lazarusscan")
        try store.save(to: saved)
        let reopened = try ResultStore.open(at: saved, readOnly: true)
        #expect(reopened.record.status == .completed)
        #expect(try reopened.record.source.matches(FileBlockDevice(imageAt: image)))
        #expect(try !reopened.record.source.matches(FileBlockDevice(imageAt: TestImages.url(forImage: "hfsplus.img"))))
    }
}
