import CarvingEngine
import CryptoKit
import DiskAccess
import Foundation
import LazarusCore
import LazarusTestSupport
import Testing
@testable import RecoveryWriter

private func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-recover-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

private func recover(_ items: [RecoverableItem], from device: BlockDevice, to dest: URL) -> RecoveryOutcome {
    var source = ArrayItemSource(items)
    return RecoveryWriter(device: device, destination: dest)
        .recover(&source, itemsTotal: items.count, bytesTotal: items.reduce(0) { $0 + $1.size })
}

/// Device whose reads start failing as "unplugged" after `limit` bytes, or with EIO on some sectors.
private final class FaultyDevice: BlockDevice, @unchecked Sendable {
    let inner: InMemoryBlockDevice
    var goneAfter: UInt64?
    var badSectors: Set<UInt64> = []
    private var read: UInt64 = 0
    init(_ data: Data) { inner = InMemoryBlockDevice(data) }
    var size: UInt64 { inner.size }
    var blockSize: Int { inner.blockSize }
    func read(at offset: UInt64, count: Int) throws -> Data {
        if let g = goneAfter, read >= g { throw BlockDeviceError.deviceGone }
        let first = offset / 512, last = (offset + UInt64(max(count, 1)) - 1) / 512
        if (first...last).contains(where: badSectors.contains) { throw BlockDeviceError.ioError(offset: offset, errno: EIO) }
        read += UInt64(count)
        return try inner.read(at: offset, count: count)
    }
}

private func item(_ name: String, path: String? = nil, origin: ItemOrigin = .filesystem, format: String = "bin",
                  extents: [Extent], size: UInt64? = nil, modified: Date? = nil) -> RecoverableItem {
    RecoverableItem(name: name, path: path, format: format, size: size ?? extents.reduce(0) { $0 + $1.length },
                    extents: extents, modified: modified, origin: origin, confidence: .high)
}

// MARK: - End to end

@Suite("Recovery: end to end", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct RecoveryEndToEndTests {
    /// Deep scan → recover → every recovered file is byte-identical to the original deleted file.
    @Test(arguments: ["carve.img", "exfat.img", "fat32.img", "hfsplus.img", "apfs.img"])
    func deepScanThenRecoverReproducesOriginals(imageName: String) async throws {
        let m = try #require(TestImages.manifest)
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: imageName))

        let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-e2e-\(UUID()).lazarusscan")
        let identity = SourceIdentity(displayName: imageName, model: nil, bsdName: nil, targetDescription: "Entire drive",
                                      size: device.size, blockSize: device.blockSize, headerSHA256: "")
        let store = try ResultStore.create(at: storeURL, record: ScanRecord(mode: .deep, source: identity, appVersion: "t", totalBytes: device.size))
        let session = ScanSession(device: device, scanners: [SequentialPass { [SignatureCarver()] }], store: store)
        #expect(await session.run() == .completed)

        // Recover everything with high confidence, walking the store with keyset paging.
        let query = ItemQuery(minimumConfidence: .high)
        var source = StoreItemSource(store: store, query: query, batch: 4)
        let dest = try tempDir()
        let outcome = RecoveryWriter(device: device, destination: dest)
            .recover(&source, itemsTotal: try store.count(query), bytesTotal: try store.totalSize(query))
        #expect(outcome.failed.isEmpty, "\(outcome.failed)")
        #expect(outcome.recovered.count == (try store.count(query)))

        // Every expected file's bytes appear among the recovered files.
        let recoveredHashes = Set(try outcome.recovered.map { try sha256($0.url) })
        let image = try #require(m.image(named: imageName))
        let expected: [String] = imageName == "carve.img"
            ? image.placements.filter { !$0.truncated }.map(\.sha256)
            : image.deletedFiles.filter { $0.recoverableAsSingleExtent && carvable(m, $0) }.map(\.sha256)
        #expect(!expected.isEmpty)
        for hash in expected { #expect(recoveredHashes.contains(hash), "\(imageName): a file wasn't recovered intact") }

        // Carved files are filed by category under "Deep Scan".
        #expect(outcome.recovered.allSatisfy { $0.url.path.contains("/\(RecoveryWriter.deepScanFolder)/") })
        let photos = try FileManager.default.contentsOfDirectory(atPath: dest.appendingPathComponent("Deep Scan/Photos").path)
        #expect(photos.contains { $0.hasPrefix("JPEG ") && $0.hasSuffix(".jpg") })
    }

    private func carvable(_ m: TestImageManifest, _ f: TestImageManifest.File) -> Bool {
        ["jpeg", "png", "heic", "pdf", "docx", "xlsx", "zip", "mp4", "mov", "cr2", "cr3", "nef", "arw", "dng"]
            .contains(m.sample(named: f.sample)?.format ?? "")
    }
}

// MARK: - Writer behaviour

@Suite("Recovery: writer")
struct RecoveryWriterBehaviourTests {
    private let bytes = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 * 7) })

    @Test func storeSourceByIDsRecoversExactlyThoseItems() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-ids-\(UUID()).lazarusscan")
        let identity = SourceIdentity(displayName: "t", model: nil, bsdName: nil, targetDescription: "", size: 0, blockSize: 512, headerSHA256: "")
        let store = try ResultStore.create(at: url, record: ScanRecord(mode: .quick, source: identity, appVersion: "t", totalBytes: 0))
        try store.insert((0..<1200).map { item("f\($0).bin", path: "p", extents: [Extent(offset: UInt64($0), length: 4)]) })
        let wanted: [Int64] = [3, 700, 1199, 42]
        var source = StoreItemSource(store: store, ids: wanted, batch: 2)
        let dest = try tempDir()
        let outcome = RecoveryWriter(device: InMemoryBlockDevice(bytes), destination: dest).recover(&source, itemsTotal: 4, bytesTotal: 16)
        #expect(outcome.recovered.map(\.name).sorted() == ["f1198.bin", "f2.bin", "f41.bin", "f699.bin"])
    }

    @Test func multiExtentItemsAreJoinedInOrderAndTrimmedToSize() throws {
        let dest = try tempDir()
        let it = item("joined.bin", path: "A", extents: [Extent(offset: 4096, length: 1000), Extent(offset: 0, length: 2000)], size: 2500)
        let outcome = recover([it], from: InMemoryBlockDevice(bytes), to: dest)
        let data = try Data(contentsOf: try #require(outcome.recovered.first).url)
        #expect(data == bytes.subdata(in: 4096..<5096) + bytes.subdata(in: 0..<1500))
    }

    @Test func originalFoldersArePreservedAndDatesRestored() throws {
        let dest = try tempDir()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let outcome = recover([item("IMG_0001.JPG", path: "DCIM/100CANON", extents: [Extent(offset: 0, length: 10)], modified: date)],
                              from: InMemoryBlockDevice(bytes), to: dest)
        let url = try #require(outcome.recovered.first?.url)
        #expect(url.path == dest.appendingPathComponent("DCIM/100CANON/IMG_0001.JPG").path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attrs[.modificationDate] as? Date == date)
    }

    @Test func clashingNamesGetNumberedAndNothingIsOverwritten() throws {
        let dest = try tempDir()
        try Data("keep me".utf8).write(to: dest.appendingPathComponent("a.txt"))
        let items = (0..<3).map { _ in item("a.txt", path: "", extents: [Extent(offset: 0, length: 5)]) }
        let outcome = recover(items, from: InMemoryBlockDevice(bytes), to: dest)
        #expect(outcome.recovered.map(\.url.lastPathComponent) == ["a (2).txt", "a (3).txt", "a (4).txt"])
        #expect(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8) == "keep me")
    }

    @Test func hostilePathsCannotEscapeTheDestination() throws {
        let dest = try tempDir()
        let items = [
            item("passwd", path: "../../../../etc", extents: [Extent(offset: 0, length: 4)]),
            item("../evil", path: "x/../../y", extents: [Extent(offset: 0, length: 4)]),
            item("a/b:c\u{0}d", path: "/abs/path", extents: [Extent(offset: 0, length: 4)]),
        ]
        let outcome = recover(items, from: InMemoryBlockDevice(bytes), to: dest)
        #expect(outcome.recovered.count == 3)
        for f in outcome.recovered {
            #expect(f.url.standardizedFileURL.path.hasPrefix(dest.standardizedFileURL.path + "/"), "\(f.url.path)")
        }
        #expect(outcome.recovered.map(\.url.lastPathComponent).contains("a-b-cd"))
    }

    @Test func symlinkInDestinationIsNotFollowed() throws {
        let dest = try tempDir()
        let outside = try tempDir().appendingPathComponent("target.txt")
        try FileManager.default.createSymbolicLink(at: dest.appendingPathComponent("x.txt"), withDestinationURL: outside)
        let outcome = recover([item("x.txt", path: "", extents: [Extent(offset: 0, length: 8)])], from: InMemoryBlockDevice(bytes), to: dest)
        #expect(outcome.recovered.first?.url.lastPathComponent == "x (2).txt")
        #expect(!FileManager.default.fileExists(atPath: outside.path), "write went through the symlink")
    }

    @Test func sanitizeRules() {
        #expect(RecoveryWriter.sanitize("..") == nil)
        #expect(RecoveryWriter.sanitize("   ") == nil)
        #expect(RecoveryWriter.sanitize(".hidden") == "hidden")
        #expect(RecoveryWriter.sanitize("Résumé — final.docx") == "Résumé — final.docx")
        let long = String(repeating: "é", count: 300) + ".jpg"
        let short = RecoveryWriter.sanitize(long)
        #expect(short.map { $0.utf8.count <= 255 && $0.hasSuffix(".jpg") } == true)
    }

    @Test func badSectorsAreZeroFilledAndCounted() throws {
        let dest = try tempDir()
        let device = FaultyDevice(bytes)
        device.badSectors = [2]
        let outcome = recover([item("f.bin", path: "", extents: [Extent(offset: 0, length: 4096)])], from: device, to: dest)
        let file = try #require(outcome.recovered.first)
        #expect(file.unreadableBytes == 512)
        let data = try Data(contentsOf: file.url)
        #expect(data.subdata(in: 1024..<1536) == Data(count: 512))
        #expect(data.subdata(in: 1536..<4096) == bytes.subdata(in: 1536..<4096))
    }

    @Test func disconnectStopsRecoveryAndRemovesThePartialFile() throws {
        let dest = try tempDir()
        let device = FaultyDevice(bytes)
        device.goneAfter = 2000  // right after ok.bin: half.bin's first read finds the drive gone
        let items = [
            item("ok.bin", path: "", extents: [Extent(offset: 0, length: 2000)]),
            item("half.bin", path: "", extents: [Extent(offset: 0, length: 60_000)]),
            item("never.bin", path: "", extents: [Extent(offset: 0, length: 10)]),
        ]
        let outcome = recover(items, from: device, to: dest)
        #expect(outcome.sourceDisconnected)
        #expect(outcome.recovered.map(\.name) == ["ok.bin"])
        #expect(outcome.failed.map(\.name) == ["half.bin"])
        #expect(outcome.skipped == 1)
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("half.bin").path))
    }

    @Test func cancellationStopsBetweenFiles() async throws {
        let dest = try tempDir()
        let items = (0..<200).map { item("f\($0).bin", path: "", extents: [Extent(offset: 0, length: 65_536)]) }
        let device = InMemoryBlockDevice(bytes)
        let task = Task.detached { recover(items, from: device, to: dest) }
        task.cancel()
        let outcome = await task.value
        #expect(outcome.wasCancelled)
        #expect(outcome.recovered.count < 200)
    }
}

// MARK: - Destination checks

@Suite("Recovery: destination")
struct DestinationTests {
    @Test func blocksSameDriveAndChecksSpace() throws {
        let dir = try tempDir()
        #expect(DestinationValidator.check(destination: dir, sourcePhysicalRoot: "disk4", requiredBytes: 10,
                                           physicalRoot: { _ in "disk4" }, freeSpace: { _ in 1 << 30 }) == .sameDriveAsSource)
        #expect(DestinationValidator.check(destination: dir, sourcePhysicalRoot: "disk4", requiredBytes: 10,
                                           physicalRoot: { _ in "disk7" }, freeSpace: { _ in 1 << 30 }) == nil)
        #expect(DestinationValidator.check(destination: dir, sourcePhysicalRoot: "disk4", requiredBytes: 100,
                                           physicalRoot: { _ in nil }, freeSpace: { _ in 50 }) == .insufficientSpace(needed: 100, available: 50))
        #expect(DestinationValidator.check(destination: dir.appendingPathComponent("missing"), sourcePhysicalRoot: nil,
                                           requiredBytes: 0) == .notAFolder)
    }

    @Test(.tags(.integration))
    func liveTempFolderResolvesToTheBootDisk() throws {
        let boot = try #require(BootVolume.bsdName().flatMap(IORegistryInspector.physicalRoot(ofBSDName:)))
        #expect(DestinationValidator.physicalRoot(ofVolumeContaining: FileManager.default.temporaryDirectory) == boot)
        // So recovering *from* the boot disk into the temp folder would be blocked.
        #expect(DestinationValidator.check(destination: FileManager.default.temporaryDirectory,
                                           sourcePhysicalRoot: boot, requiredBytes: 0) == .sameDriveAsSource)
    }
}

extension Tag {
    @Tag static var integration: Self
}
