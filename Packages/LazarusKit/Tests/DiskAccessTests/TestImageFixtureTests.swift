import CryptoKit
import Foundation
import Testing
@testable import DiskAccess
import LazarusTestSupport

// Checks the generated sample images and manifest (scripts/make-test-images.sh).
// These tests check the *fixtures*, not a parser: if one fails, the generator is broken
// or a macOS update changed how the system tools lay out filesystems.

private let manifest = TestImages.manifest
private let samples = manifest?.samples ?? []
private let filesystemImages = manifest?.images.filter { !$0.files.isEmpty } ?? []

extension Data {
    fileprivate var sha256: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
    fileprivate func bytes(_ offset: Int, _ count: Int) -> [UInt8] { Array(self[offset..<offset + count]) }
    fileprivate func ascii(_ offset: Int, _ count: Int) -> String { String(decoding: bytes(offset, count), as: UTF8.self) }
    fileprivate func contains(_ s: String) -> Bool { range(of: Data(s.utf8)) != nil }
    fileprivate func u32be(_ o: Int) -> UInt32 { bytes(o, 4).reduce(0) { $0 << 8 | UInt32($1) } }
    fileprivate func u32le(_ o: Int) -> UInt32 { bytes(o, 4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }

    /// Top-level ISO-BMFF boxes as (type, offset, size); `nil` if they don't tile the data exactly.
    fileprivate func bmffBoxes() -> [(String, Int, Int)]? {
        var boxes: [(String, Int, Int)] = []
        var o = 0
        while o + 8 <= count {
            var size = Int(u32be(o))
            if size == 1 { size = Int(bytes(o + 8, 8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
            guard size >= 8, o + size <= count else { return nil }
            boxes.append((ascii(o + 4, 4), o, size))
            o += size
        }
        return o == count ? boxes : nil
    }
}

extension TestImageManifest.Image: CustomTestStringConvertible {
    public var testDescription: String { name }
}

extension TestImageManifest.Sample: CustomTestStringConvertible {
    public var testDescription: String { name }
}

private func read(_ url: URL) throws -> Data { try Data(contentsOf: url, options: .alwaysMapped) }

@Suite("Sample image fixtures", .enabled(if: TestImages.isAvailable, Comment(rawValue: TestImages.missingMessage)))
struct TestImageFixtureTests {
    @Test func manifestIsCurrent() throws {
        let m = try #require(manifest)
        #expect(m.version == TestImageManifest.currentVersion)
        #expect(Set(m.images.map(\.name)).isSuperset(of: ["exfat.img", "fat32.img", "hfsplus.img", "apfs.img", "gpt.img", "mbr.img", "carve.img"]))
        // Every carving format the app promises has at least one sample.
        let formats = Set(m.samples.map(\.format))
        for f in ["jpeg", "png", "pdf", "docx", "xlsx", "zip", "cr2", "cr3", "nef", "arw", "dng"] {
            #expect(formats.contains(f), "missing \(f) sample")
        }
    }

    // MARK: Samples: the format "oracle" the carving engine is tested against

    @Test(arguments: samples)
    func sampleMatchesManifestAndFormatMarkers(_ sample: TestImageManifest.Sample) throws {
        let d = try read(TestImages.url(forSample: sample.name))
        #expect(d.count == sample.size)
        #expect(d.sha256 == sample.sha256)

        switch sample.format {
        case "jpeg":
            #expect(d.bytes(0, 3) == [0xFF, 0xD8, 0xFF])
            #expect(d.bytes(d.count - 2, 2) == [0xFF, 0xD9])
        case "png":
            #expect(d.bytes(0, 8) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            #expect(d.ascii(d.count - 8, 4) == "IEND")
        case "pdf":
            #expect(d.ascii(0, 5) == "%PDF-")
            #expect(d.suffix(32).contains("%%EOF"))
        case "zip", "docx", "xlsx":
            #expect(d.bytes(0, 4) == [0x50, 0x4B, 0x03, 0x04])
            #expect(d.bytes(d.count - 22, 4) == [0x50, 0x4B, 0x05, 0x06], "EOCD must end the file")
            let firstName = d.ascii(30, Int(d[26]) | Int(d[27]) << 8)
            #expect((firstName == "[Content_Types].xml") == (sample.format != "zip"))
            if sample.format == "docx" { #expect(d.contains("word/document.xml")) }
            if sample.format == "xlsx" { #expect(d.contains("xl/workbook.xml")) }
        case "heic", "mp4", "mov", "cr3":
            let boxes = try #require(d.bmffBoxes(), "top-level boxes must tile the file exactly")
            #expect(boxes.first?.0 == "ftyp")
            let brand = d.ascii(8, 4)
            let types = boxes.map(\.0)
            switch sample.format {
            case "heic": #expect(["heic", "mif1", "heix"].contains(brand))
            case "cr3": #expect(brand == "crx ")
            case "mp4":
                #expect(brand != "qt  ")
                #expect(types.firstIndex(of: "moov")! < types.firstIndex(of: "mdat")!, "fast-start: moov first")
            default:  // mov
                #expect(brand == "qt  ")
                #expect(types.firstIndex(of: "moov")! > types.firstIndex(of: "mdat")!, "moov at end")
            }
        case "cr2":
            #expect(d.ascii(0, 4) == "II*\u{0}")
            #expect(d.bytes(8, 4) == [0x43, 0x52, 0x02, 0x00])
        case "nef":
            #expect(d.ascii(0, 4) == "MM\u{0}*")
            #expect(d.contains("NIKON"))
        case "arw":
            #expect(d.ascii(0, 4) == "II*\u{0}")
            #expect(d.contains("SONY"))
        case "dng":
            #expect(d.ascii(0, 4) == "II*\u{0}")
            #expect(d.range(of: Data([0x12, 0xC6, 0x01, 0x00])) != nil, "DNGVersion tag (0xC612, BYTE)")
        default:
            break
        }
    }

    // MARK: Filesystem images

    @Test(arguments: filesystemImages)
    func filesystemImageHasExpectedSuperblock(_ image: TestImageManifest.Image) throws {
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        #expect(device.size == image.size)
        switch image.filesystem {
        case "exFAT": #expect(try device.read(at: 3, count: 8) == Data("EXFAT   ".utf8))
        case "FAT32": #expect(try device.read(at: 82, count: 8) == Data("FAT32   ".utf8))
        case "HFS+": #expect(try device.read(at: 1024, count: 2) == Data("H+".utf8))
        case "APFS": #expect(try device.read(at: 32, count: 4) == Data("NXSB".utf8))
        default: Issue.record("unexpected filesystem \(image.filesystem)")
        }
    }

    @Test(arguments: filesystemImages)
    func scenarioWasWrittenAndDeleted(_ image: TestImageManifest.Image) throws {
        #expect(image.liveFiles.map(\.path).sorted() == ["DCIM/100LAZAR/IMG_0001.JPG", "Documents/notes.txt", "Temp/filler-b.bin"])
        #expect(image.deletedFiles.contains { $0.tags.contains("in-deleted-directory") })
        #expect(image.deletedFiles.contains { $0.tags.contains("possibly-fragmented") })
        #expect(image.deletedFiles.contains { $0.tags.contains("long-unicode-name") })
    }

    /// The point of the fixtures: deleted files' data is still physically on the image, so a correct
    /// parser *can* recover it. The generator measures where each file landed; check that against the
    /// actual bytes and pin the scenarios recovery tests depend on.
    @Test(arguments: filesystemImages)
    func deletedFileContentsRemainOnDisk(_ image: TestImageManifest.Image) throws {
        let disk = try read(TestImages.url(forImage: image.name))
        for file in image.files where file.size >= 512 {
            let sample = try read(TestImages.url(forSample: file.sample))
            if let offset = file.dataOffset.map(Int.init) {
                #expect(disk.subdata(in: offset..<offset + 512) == sample.prefix(512), "\(image.name): \(file.path)")
                if file.contiguous == true {
                    #expect(disk.subdata(in: offset..<offset + file.size) == sample)
                }
            } else {
                // Only the deliberately freed filler may have been overwritten.
                #expect(file.tags.contains("fragmentation-setup"), "\(image.name): \(file.path) was overwritten")
            }
        }
        let recoverable = image.deletedFiles.filter(\.recoverableAsSingleExtent).map(\.path)
        #expect(recoverable.contains("DCIM/100LAZAR/IMG_0002.JPG"))
        #expect(recoverable.contains("Trip/beach.jpg"))
    }

    /// FAT32 reuses the first free clusters, so the big JPEG lands in the hole the filler left and
    /// continues after it: a guaranteed fragmented deleted file for the FAT parser tests.
    @Test func fat32BigFileIsFragmented() throws {
        let image = try #require(manifest?.image(named: "fat32.img"))
        let big = try #require(image.files.first { $0.tags.contains("possibly-fragmented") })
        #expect(big.dataOffset != nil)
        #expect(big.contiguous == false)
    }

    // MARK: Partitioned images

    @Test func gptImageHasHeaderAndPartitionsAtRecordedOffsets() throws {
        let image = try #require(manifest?.image(named: "gpt.img"))
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        #expect(try device.read(at: 512, count: 8) == Data("EFI PART".utf8))
        #expect(image.partitions.map(\.filesystem) == ["exFAT", "HFS+"])
        for p in image.partitions {
            switch p.filesystem {
            case "exFAT": #expect(try device.read(at: p.offset + 3, count: 8) == Data("EXFAT   ".utf8))
            case "HFS+": #expect(try device.read(at: p.offset + 1024, count: 2) == Data("H+".utf8))
            default: Issue.record("unexpected \(p.filesystem)")
            }
            #expect(p.files.contains { $0.deleted })
        }
    }

    @Test func mbrImageHasFAT32PartitionAtRecordedOffset() throws {
        let image = try #require(manifest?.image(named: "mbr.img"))
        let mbr = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name)).read(at: 0, count: 512)
        #expect(mbr.bytes(510, 2) == [0x55, 0xAA])
        let type = mbr[446 + 4]
        #expect([0x0B, 0x0C].contains(type), "FAT32 partition type")
        let part = try #require(image.partitions.first)
        #expect(UInt64(mbr.u32le(446 + 8)) * 512 == part.offset)
        let device = try FileBlockDevice(imageAt: TestImages.url(forImage: image.name))
        #expect(try device.read(at: part.offset + 82, count: 8) == Data("FAT32   ".utf8))
    }

    // MARK: Carving corpus

    @Test func carvingPlacementsAreExactAndDecoysAreDistinct() throws {
        let m = try #require(manifest)
        let image = try #require(m.image(named: "carve.img"))
        let disk = try read(TestImages.url(forImage: image.name))
        #expect(UInt64(disk.count) == image.size)

        for p in image.placements {
            let slice = disk.subdata(in: Int(p.offset)..<Int(p.offset) + p.length)
            #expect(slice.sha256 == p.sha256, "\(p.sample) at \(p.offset)")
            let sample = try read(TestImages.url(forSample: p.sample))
            #expect(p.truncated ? p.length < sample.count && slice == sample.prefix(p.length) : slice == sample)
            #expect(p.offset % 512 == 0, "placements are at least sector aligned")
        }
        #expect(image.placements.contains { $0.truncated })
        #expect(image.placements.contains { $0.offset % 4096 != 0 }, "one sample is not cluster-aligned")

        let occupied = image.placements.map { $0.offset..<($0.offset + UInt64($0.length)) }
        for d in m.decoys {
            #expect(!occupied.contains { $0.contains(d.offset) }, "decoy at \(d.offset) overlaps a real file")
        }
        #expect(Set(m.decoys.map(\.looksLike)).isSuperset(of: ["jpeg", "png", "pdf", "zip"]))
    }
}
