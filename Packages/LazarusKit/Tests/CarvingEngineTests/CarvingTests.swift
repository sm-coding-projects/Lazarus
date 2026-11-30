import CryptoKit
import DiskAccess
import Foundation
import LazarusCore
import LazarusTestSupport
import Testing
@testable import CarvingEngine

// MARK: - Helpers

/// Runs a real deep scan (ScanSession → SequentialPass → SignatureCarver) and returns the items,
/// ordered by offset.
func deepScan(_ device: BlockDevice, chunkSize: Int = 4 << 20) async throws -> [RecoverableItem] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-carve-\(UUID()).lazarusscan")
    defer { try? FileManager.default.removeItem(at: url) }
    let identity = SourceIdentity(displayName: "test", model: nil, bsdName: nil, targetDescription: "Entire drive",
                                  size: device.size, blockSize: device.blockSize, headerSHA256: "")
    let store = try ResultStore.create(at: url, record: ScanRecord(mode: .deep, source: identity, appVersion: "test", totalBytes: device.size))
    let session = ScanSession(device: device, scanners: [SequentialPass(chunkSize: chunkSize) { [SignatureCarver()] }], store: store)
    let status = await session.run()
    #expect(status == .completed)
    return try store.items(limit: 100_000).map(\.item).sorted { $0.extents[0].offset < $1.extents[0].offset }
}

func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

/// Bytes an item's extents point at.
func contents(of item: RecoverableItem, in device: BlockDevice) throws -> Data {
    try item.extents.reduce(into: Data()) { $0.append(try device.read(at: $1.offset, count: Int($1.length))) }
}

private let manifest = TestImages.manifest
/// Formats the deep scan is expected to recognise.
let carvableFormats: Set<String> = ["jpeg", "png", "heic", "pdf", "docx", "xlsx", "zip", "mp4", "mov",
                                    "cr2", "cr3", "nef", "arw", "dng"]

// MARK: - Carving corpus

@Suite("Carving: corpus", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct CarvingCorpusTests {
    /// The corpus is the ground truth: every complete sample must come back byte for byte,
    /// truncated ones must be flagged low-confidence, decoys must be rejected, and nothing else
    /// may be reported. Run with a tiny chunk size too, so files span many chunks.
    @Test(arguments: [64 << 10, 4 << 20])
    func carvesEveryPlacementExactlyAndNothingElse(chunkSize: Int) async throws {
        let m = try #require(manifest)
        let image = try #require(m.image(named: "carve.img"))
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        let items = try await deepScan(device, chunkSize: chunkSize)
        let byOffset = Dictionary(items.map { ($0.extents[0].offset, $0) }, uniquingKeysWith: { a, _ in a })

        for p in image.placements {
            let sample = try #require(m.sample(named: p.sample))
            let item = try #require(byOffset[p.offset], "\(p.sample) at \(p.offset) not found")
            #expect(item.format == sample.format, "\(p.sample)")
            #expect(item.origin == .carved)
            if p.truncated {
                #expect(item.confidence == .low, "truncated \(p.sample) should be low confidence")
                #expect(item.note != nil)
            } else {
                #expect(item.size == UInt64(sample.size), "\(p.sample): size")
                #expect(item.confidence == .high, "\(p.sample): confidence")
                #expect(sha256(try contents(of: item, in: device)) == sample.sha256, "\(p.sample): bytes")
            }
        }
        for d in m.decoys {
            #expect(byOffset[d.offset] == nil, "decoy \(d.looksLike) at \(d.offset) was reported")
        }
        #expect(items.count == image.placements.count, "unexpected extra items: \(items.map(\.name))")
    }

    @Test func carvedNamesAreGeneratedPerFormat() async throws {
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: "carve.img"))
        let names = try await deepScan(device).map(\.name)
        #expect(names.contains("JPEG 000001.jpg"))
        #expect(names.contains("Word Document 000001.docx"))
        #expect(names.contains("CR3 000001.cr3"))
    }

    @Test func jpegCaptureDateComesFromEXIF() async throws {
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: "carve.img"))
        let jpeg = try #require(try await deepScan(device).first { $0.format == "jpeg" && $0.confidence == .high })
        let date = try #require(jpeg.modified)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute], from: date)
        #expect((c.year, c.month, c.day, c.hour, c.minute) == (2024, 6, 1, 12, 0))
    }
}

// MARK: - Filesystem images

private let carvingImages: [TestImageManifest.Image] = manifest?.images.filter { !$0.files.isEmpty || !$0.partitions.isEmpty } ?? []

extension TestImageManifest.Image: CustomTestStringConvertible {
    public var testDescription: String { name }
}

@Suite("Carving: filesystem images", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct CarvingFilesystemTests {
    /// Deep scan ignores the filesystem entirely, so every deleted file stored in one piece
    /// must be found at the exact offset where the generator measured it, byte for byte.
    @Test(arguments: carvingImages)
    func recoversEveryContiguousDeletedFile(_ image: TestImageManifest.Image) async throws {
        let m = try #require(manifest)
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        let items = try await deepScan(device)
        let byOffset = Dictionary(items.map { ($0.extents[0].offset, $0) }, uniquingKeysWith: { a, _ in a })

        let files = image.files + image.partitions.flatMap(\.files)
        var checked = 0
        for file in files where file.deleted && file.recoverableAsSingleExtent {
            guard let sample = m.sample(named: file.sample), carvableFormats.contains(sample.format) else { continue }
            let item = try #require(byOffset[file.dataOffset!], "\(image.name): \(file.path) not carved")
            #expect(item.format == sample.format, "\(image.name): \(file.path)")
            #expect(item.size == UInt64(file.size), "\(image.name): \(file.path) size")
            #expect(item.confidence == .high, "\(image.name): \(file.path) confidence")
            #expect(sha256(try contents(of: item, in: device)) == file.sha256, "\(image.name): \(file.path) bytes")
            checked += 1
        }
        #expect(checked >= 2, "\(image.name): too few deleted files checked")  // partitions hold 2 deleted files each
    }

    /// Carving assumes contiguity, so the fragmented photo can't come back intact. It must be
    /// found, but must not be reported as fully intact.
    @Test(arguments: carvingImages.filter { $0.files.contains { $0.tags.contains("fragmented") } })
    func fragmentedFileIsFoundButNotTrusted(_ image: TestImageManifest.Image) async throws {
        let big = try #require(image.files.first { $0.tags.contains("fragmented") })
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        let item = try #require(try await deepScan(device).first { $0.extents[0].offset == big.dataOffset })
        #expect(item.format == "jpeg")
        #expect(item.confidence < .high, "\(image.name): fragmented JPEG reported as intact")
        #expect(item.note != nil)
    }
}

// MARK: - Unit tests on synthetic bytes

@Suite("Carving: rules")
struct CarvingRuleTests {
    private func png(width: UInt32 = 1, corruptCRC: Bool = false, dropIEND: Bool = false) -> Data {
        func chunk(_ type: String, _ body: [UInt8]) -> Data {
            var d = Data()
            d.append(contentsOf: withUnsafeBytes(of: UInt32(body.count).bigEndian, Array.init))
            let typed = Data(type.utf8) + Data(body)
            d.append(typed)
            var crc = CRC32.checksum(typed)
            if corruptCRC && type == "IDAT" { crc ^= 1 }
            d.append(contentsOf: withUnsafeBytes(of: crc.bigEndian, Array.init))
            return d
        }
        var ihdr = withUnsafeBytes(of: width.bigEndian, Array.init) + withUnsafeBytes(of: UInt32(1).bigEndian, Array.init)
        ihdr += [8, 2, 0, 0, 0]
        var d = Data(PNGCarver.signature) + chunk("IHDR", ihdr) + chunk("IDAT", [0x78, 0x9C, 1, 2, 3, 4])
        if !dropIEND { d += chunk("IEND", []) }
        return d
    }

    private func disk(_ parts: [(UInt64, Data)], size: Int = 64 << 10) -> InMemoryBlockDevice {
        var d = Data(count: size)
        for (offset, bytes) in parts { d.replaceSubrange(Int(offset)..<Int(offset) + bytes.count, with: bytes) }
        return InMemoryBlockDevice(d)
    }

    @Test func pngCRCFailureLowersConfidence() async throws {
        let good = png(), bad = png(corruptCRC: true), cut = png(dropIEND: true)
        let items = try await deepScan(disk([(0, good), (4096, bad), (8192, cut)]))
        #expect(items.map(\.confidence) == [.high, .medium, .low])
        #expect(items[0].size == UInt64(good.count))
    }

    @Test func onlySectorAlignedHeadersAreConsidered() async throws {
        let items = try await deepScan(disk([(100, png()), (1024, png())]))
        #expect(items.map { $0.extents[0].offset } == [1024])
    }

    @Test func headerInLastBytesOfAChunkIsStillFound() async throws {
        // PNG starting at the last sector of the first 64 KiB chunk, spilling into the next one.
        let p = png(width: 7)
        let items = try await deepScan(disk([((64 << 10) - 512, p)], size: 192 << 10), chunkSize: 64 << 10)
        #expect(items.count == 1)
        #expect(items.first?.size == UInt64(p.count))
    }

    @Test func embeddedFilesInsideACarvedFileAreNotReportedTwice() async throws {
        // An MP4 whose mdat holds a PNG at a sector-aligned offset (like a thumbnail in a video).
        let payload = Data(count: 512 - 16) + png() + Data(count: 1000)
        var mp4 = Data([0, 0, 0, 16]) + Data("ftypisom".utf8) + Data([0, 0, 0, 0])  // ftyp (16)
        mp4 += Data([0, 0, 0, 8]) + Data("moov".utf8)
        mp4 += withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian, { Data($0) }) + Data("mdat".utf8) + payload
        let items = try await deepScan(disk([(0, mp4)]))
        #expect(items.map(\.format) == ["mp4"])
        #expect(items.first?.size == UInt64(mp4.count))
    }

    @Test func randomDataProducesNothing() async throws {
        var rng = SystemRandomNumberGenerator()
        var bytes = Data((0..<(4 << 20)).map { _ in UInt8.random(in: 0...255, using: &rng) })
        // Plant bare signatures with garbage after them at aligned offsets.
        for (i, sig) in [[0xFF, 0xD8, 0xFF, 0xE0], [0x50, 0x4B, 0x03, 0x04], [0x49, 0x49, 0x2A, 0x00], Array("%PDF-1.4".utf8)].enumerated() {
            bytes.replaceSubrange(i * 4096..<i * 4096 + sig.count, with: sig)
        }
        let items = try await deepScan(InMemoryBlockDevice(bytes))
        #expect(items.isEmpty, "\(items.map(\.name))")
    }

    @Test func zipSubtypeFromEntryNames() {
        #expect(ZIPCarver.subtype(["[Content_Types].xml", "_rels/.rels", "word/document.xml"]) == "docx")
        #expect(ZIPCarver.subtype(["[Content_Types].xml", "xl/workbook.xml"]) == "xlsx")
        #expect(ZIPCarver.subtype(["[Content_Types].xml", "ppt/presentation.xml"]) == "pptx")
        #expect(ZIPCarver.subtype(["readme.txt", "word/document.xml"]) == "zip")
    }

    @Test func bmffBrands() {
        #expect(BMFFCarver.format(major: "qt  ", compatible: []) == "mov")
        #expect(BMFFCarver.format(major: "crx ", compatible: ["isom"]) == "cr3")
        #expect(BMFFCarver.format(major: "mif1", compatible: ["heic"]) == "heic")
        #expect(BMFFCarver.format(major: "isom", compatible: ["iso2", "avc1", "mp41"]) == "mp4")
    }

    @Test func exifDateParsing() {
        let d = TIFFStructure.exifDate("2023:12:31 23:59:58")
        let c = d.map { Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: $0) }
        #expect(c?.year == 2023 && c?.month == 12 && c?.day == 31 && c?.hour == 23 && c?.second == 58)
        #expect(TIFFStructure.exifDate("0000:00:00 00:00:00") == nil, "cameras write zeros when the clock isn't set")
    }
}
