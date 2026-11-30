import CryptoKit
import DiskAccess
import Foundation
import LazarusCore
import LazarusTestSupport
import RecoveryWriter
import Testing
@testable import FilesystemParsers

// MARK: - Helpers

private func quickScan(_ device: BlockDevice) async throws -> (ScanStatus, [RecoverableItem]) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-qs-\(UUID()).lazarusscan")
    let identity = SourceIdentity(displayName: "t", model: nil, bsdName: nil, targetDescription: "", size: device.size,
                                  blockSize: device.blockSize, headerSHA256: "")
    let store = try ResultStore.create(at: url, record: ScanRecord(mode: .quick, source: identity, appVersion: "t", totalBytes: 0))
    let status = await ScanSession(device: device, scanners: [QuickScanner()], store: store).run()
    return (status, try store.items(limit: 100_000).map(\.item))
}

private func bytes(of item: RecoverableItem, in device: BlockDevice) throws -> Data {
    try item.extents.reduce(into: Data()) { $0.append(try device.read(at: $1.offset, count: Int($1.length))) }
}

private func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

private func fullPath(_ item: RecoverableItem) -> String {
    [item.path ?? "", item.name].filter { !$0.isEmpty }.joined(separator: "/")
}

/// Finds the result for a manifest file. On FAT, a deleted 8.3 name without a long-name entry loses
/// its first character for good ("IMG_0002.JPG" → "_MG_0002.JPG"); every FAT undelete tool has this
/// limitation, so it's accepted, but nothing else may differ.
private func match(_ file: TestImageManifest.File, in items: [RecoverableItem], fat: Bool) -> RecoverableItem? {
    if let exact = items.first(where: { fullPath($0) == file.path }) { return exact }
    guard fat else { return nil }
    let folder = (file.path as NSString).deletingLastPathComponent
    let name = (file.path as NSString).lastPathComponent
    return items.first { ($0.path ?? "") == folder && $0.name == "_" + name.dropFirst() && $0.size == UInt64(file.size) }
}

private let manifest = TestImages.manifest

private struct Case: CustomTestStringConvertible, Sendable {
    let image: String
    let fat: Bool
    var testDescription: String { image }
}

private let cases = [Case(image: "exfat.img", fat: false), Case(image: "fat32.img", fat: true),
                     Case(image: "gpt.img", fat: false), Case(image: "mbr.img", fat: true)]

// MARK: - Against the generated images

@Suite("Quick scan: FAT and exFAT images", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct QuickScanImageTests {
    /// Every deleted file comes back with its original name and folder, its exact size, and,
    /// unless it was deliberately fragmented, high confidence and byte-identical contents.
    @Test(arguments: cases)
    fileprivate func recoversEveryDeletedFileWithNameAndFolder(_ c: Case) async throws {
        let image = try #require(manifest?.image(named: c.image))
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: c.image))
        let (status, items) = try await quickScan(device)
        #expect(status == .completed)

        let files = image.files + image.partitions.filter { ["exFAT", "FAT32"].contains($0.filesystem) }.flatMap(\.files)
        let deleted = files.filter(\.deleted)
        #expect(!deleted.isEmpty)
        for file in deleted {
            let item = try #require(match(file, in: items, fat: c.fat), "\(c.image): \(file.path) not found")
            #expect(item.origin == .filesystem)
            #expect(item.isDeleted)
            #expect(item.size == UInt64(file.size), "\(file.path): size")
            #expect(item.modified != nil, "\(file.path): date")
            #expect(sha256(try bytes(of: item, in: device)) == file.sha256, "\(c.image): \(file.path) bytes differ")
            if file.tags.contains("fragmented") {
                #expect(item.confidence == .medium, "fragmented files are rebuilt heuristically")
                #expect(item.extents.count > 1)
            } else {
                #expect(item.confidence == .high, "\(c.image): \(file.path) confidence \(item.confidence)")
            }
        }
    }

    @Test(arguments: cases)
    fileprivate func liveFilesAreNotReported(_ c: Case) async throws {
        let image = try #require(manifest?.image(named: c.image))
        let (_, items) = try await quickScan(try FileBlockDevice(imageAt: TestImages.url(forImage: c.image)))
        let live = (image.files + image.partitions.flatMap(\.files)).filter { !$0.deleted }.map(\.path)
        for path in live { #expect(!items.contains { fullPath($0) == path }, "\(path) is live but was reported") }
    }

    @Test func longUnicodeNamesSurviveOnFAT32() async throws {
        let (_, items) = try await quickScan(try FileBlockDevice(imageAt: TestImages.url(forImage: "fat32.img")))
        #expect(items.contains { fullPath($0) == "Documents/Résumé — final version (2024).docx" })
        #expect(items.contains { fullPath($0) == "DCIM/100LAZAR/IMG_0004.HEIC" }, "4-letter extension needs a long name entry")
    }

    @Test func filesInDeletedFoldersKeepTheirFolder() async throws {
        for image in ["exfat.img", "fat32.img"] {
            let (_, items) = try await quickScan(try FileBlockDevice(imageAt: TestImages.url(forImage: image)))
            #expect(items.filter { $0.path == "Trip" }.count == 2, "\(image)")
        }
    }

    /// The deleted fillers whose space the big photo later reused must not claim to be intact.
    @Test(arguments: ["exfat.img", "fat32.img"])
    func filesWhoseSpaceWasReusedAreFlagged(_ image: String) async throws {
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image))
        let (_, items) = try await quickScan(device)
        let big = try #require(items.first { $0.size == 1_106_894 || $0.name.hasSuffix("_0010.JPG") })
        let bigRanges = big.extents.map { $0.offset..<$0.end }
        let victims = items.filter { item in
            item.path == "Fill" && item.extents.contains { e in bigRanges.contains { $0.overlaps(e.offset..<e.end) } }
        }
        #expect(!victims.isEmpty)
        #expect(victims.allSatisfy { $0.confidence == .low && $0.note?.contains("later used") == true })
    }

    @Test func otherFilesystemsAreSkippedCleanly() async throws {
        for image in ["hfsplus.img", "apfs.img"] {
            let (status, items) = try await quickScan(try FileBlockDevice(imageAt: TestImages.url(forImage: image)))
            #expect(status == .completed)
            #expect(items.isEmpty)
        }
    }

    @Test func volumesAreFoundThroughPartitionTables() throws {
        let gpt = try QuickScanner.detectVolumes(on: FileBlockDevice(imageAt: TestImages.url(forImage: "gpt.img")))
        let gptManifest = try #require(manifest?.image(named: "gpt.img"))
        #expect(gpt.map(\.offset) == gptManifest.partitions.map(\.offset))
        #expect(gpt.map(\.filesystem) == [.exFAT, .hfsPlus])

        let mbr = try QuickScanner.detectVolumes(on: FileBlockDevice(imageAt: TestImages.url(forImage: "mbr.img")))
        #expect(mbr.map(\.offset) == [try #require(manifest?.image(named: "mbr.img")?.partitions.first?.offset)])
        #expect(mbr.map(\.filesystem) == [.fat32])

        let raw = try QuickScanner.detectVolumes(on: FileBlockDevice(imageAt: TestImages.url(forImage: "exfat.img")))
        #expect(raw.map(\.offset) == [0], "unpartitioned volume is the whole device")
    }

    /// Quick scan → recover: files come back under their original names and folders, intact.
    @Test func quickScanThenRecoverKeepsNamesAndContents() async throws {
        let image = try #require(manifest?.image(named: "exfat.img"))
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: "exfat.img"))
        let (_, items) = try await quickScan(device)
        let wanted = items.filter { $0.path != "Fill" }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-qsr-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        var source = ArrayItemSource(wanted)
        let outcome = RecoveryWriter(device: device, destination: dest)
            .recover(&source, itemsTotal: wanted.count, bytesTotal: wanted.reduce(0) { $0 + $1.size })
        #expect(outcome.failed.isEmpty)
        for file in image.deletedFiles {
            let url = dest.appendingPathComponent(file.path)
            #expect(sha256(try Data(contentsOf: url)) == file.sha256, "\(file.path)")
        }
    }
}

// MARK: - Units

@Suite("Quick scan: rules")
struct QuickScanRuleTests {
    @Test func lfnChecksumMatchesSpecificationLoop() {
        // The loop as written in the Microsoft FAT specification (ChkSum), with explicit branches.
        func spec(_ name: [UInt8]) -> UInt8 {
            var sum: UInt8 = 0
            for c in name { sum = ((sum & 1) != 0 ? 0x80 : 0) &+ (sum >> 1) &+ c }
            return sum
        }
        for name in ["FILENAMEEXT", "IMG_0004HEI", "R~1     DOC", "\u{E5}ESUME  DOC"] {
            let bytes = Array(name.unicodeScalars.map { UInt8($0.value) })
            #expect(FATParser.checksum(bytes) == spec(bytes), "\(name)")
        }
    }

    @Test func dosTimestamps() throws {
        // 2024-06-01 12:34:56: date = (44 << 9) | (6 << 5) | 1, time = (12 << 11) | (34 << 5) | 28
        let d = try #require(DOSTime.date(date: 44 << 9 | 6 << 5 | 1, time: 12 << 11 | 34 << 5 | 28, utcOffsetMinutes: 0))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        #expect((c.year, c.month, c.day, c.hour, c.minute, c.second) == (2024, 6, 1, 12, 34, 56))
        #expect(DOSTime.date(date: 0, time: 0) == nil)
    }

    @Test func exfatUTCOffsetIsApplied() throws {
        // Same local wall time, offset +2:00 (8 × 15 min, valid bit set) vs UTC.
        var entry = Data(count: 32)
        let packed = UInt32(44 << 9 | 6 << 5 | 1) << 16 | UInt32(12 << 11)
        for i in 0..<4 { entry[12 + i] = UInt8(truncatingIfNeeded: packed >> (8 * UInt32(i))) }
        entry[23] = 0x80 | 8
        let plus2 = try #require(ExFATParser.timestamp(entry, at: 12, centiseconds: 21, utcOffset: 23))
        entry[23] = 0x80
        let utc = try #require(ExFATParser.timestamp(entry, at: 12, centiseconds: 21, utcOffset: 23))
        #expect(utc.timeIntervalSince(plus2) == 2 * 3600)
    }

    @Test func overlapResolverDowngradesTheOlderFile() {
        func item(_ name: String, _ offset: UInt64, _ t: TimeInterval) -> RecoverableItem {
            RecoverableItem(name: name, format: "bin", size: 100, extents: [Extent(offset: offset, length: 100)],
                            modified: Date(timeIntervalSince1970: t), origin: .filesystem, confidence: .high)
        }
        let resolved = OverlapResolver.resolve([item("old", 0, 1000), item("new", 50, 2000), item("apart", 500, 1500)])
        #expect(resolved.map(\.confidence) == [.low, .high, .high])
        let tie = OverlapResolver.resolve([item("a", 0, 1000), item("b", 0, 1000)])
        #expect(tie.map(\.confidence) == [.medium, .medium])
    }

    @Test func formatFromExtensions() {
        #expect(formatFromExtension("IMG_0001.JPG") == "jpeg")
        #expect(formatFromExtension("Budget.xlsx") == "xlsx")
        #expect(formatFromExtension("README") == "file")
    }
}
