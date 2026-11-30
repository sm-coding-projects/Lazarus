// Builds the sample disk images used by the Lazarus test suite.
//
//   swiftc … -o TestImageGenerator && ./TestImageGenerator <output-dir> [--only exfat,fat32,…]
//
// Normally run via scripts/make-test-images.sh. Needs no root: raw images are attached with
// hdiutil, formatted with the system newfs_* tools, populated through the mounted filesystem,
// then files are deleted so their metadata and data stay on disk for recovery tests.

import Foundation

typealias Manifest = TestImageManifest

// MARK: - Scenario

struct PlannedFile {
    let path: String
    let sample: String
    let deleted: Bool
    var tags: [String] = []
}

/// The same scenario is written to every filesystem image so parser tests can share expectations.
let mainScenario: [PlannedFile] = [
    .init(path: "DCIM/100LAZAR/IMG_0001.JPG", sample: "photo-1.jpg", deleted: false),
    .init(path: "DCIM/100LAZAR/IMG_0002.JPG", sample: "photo-2.jpg", deleted: true),
    .init(path: "DCIM/100LAZAR/IMG_0003.PNG", sample: "photo-3.png", deleted: true),
    .init(path: "DCIM/100LAZAR/IMG_0004.HEIC", sample: "photo-4.heic", deleted: true),
    .init(path: "Documents/notes.txt", sample: "notes.txt", deleted: false),
    .init(path: "Documents/Report.pdf", sample: "report.pdf", deleted: true),
    .init(path: "Documents/Letter.docx", sample: "letter.docx", deleted: true),
    .init(path: "Documents/Résumé — final version (2024).docx", sample: "resume.docx", deleted: true, tags: ["long-unicode-name"]),
    .init(path: "Documents/Budget.xlsx", sample: "budget.xlsx", deleted: true),
    .init(path: "Archive/bundle.zip", sample: "bundle.zip", deleted: true),
    .init(path: "Videos/clip.mp4", sample: "clip.mp4", deleted: true),
    .init(path: "Videos/clip.mov", sample: "clip.mov", deleted: true),
    .init(path: "RAW/IMG_0005.CR2", sample: "canon.cr2", deleted: true),
    .init(path: "RAW/DSC_0006.NEF", sample: "nikon.nef", deleted: true),
    .init(path: "RAW/DSC07.ARW", sample: "sony.arw", deleted: true),
    .init(path: "RAW/IMG_0008.DNG", sample: "adobe.dng", deleted: true),
    .init(path: "RAW/IMG_0009.CR3", sample: "canon.cr3", deleted: true),
    .init(path: "Trip/beach.jpg", sample: "trip-1.jpg", deleted: true, tags: ["in-deleted-directory"]),
    .init(path: "Trip/sunset.jpg", sample: "trip-2.jpg", deleted: true, tags: ["in-deleted-directory"]),
]

/// Smaller scenario for each partition of the partitioned images.
let partitionScenario: [PlannedFile] = [
    .init(path: "DCIM/IMG_0001.JPG", sample: "photo-1.jpg", deleted: false),
    .init(path: "DCIM/IMG_0002.JPG", sample: "photo-2.jpg", deleted: true),
    .init(path: "Report.pdf", sample: "report.pdf", deleted: true),
]

struct Populator {
    let samples: [String: Data]

    /// Writes the scenario under `root`, then deletes the files marked `deleted`.
    ///
    /// With `fragment`, it also creates a deleted file that is fragmented on every filesystem, no
    /// matter how its allocator picks free space:
    ///   1. fill all remaining free space with 64 KiB filler files,
    ///   2. delete every other filler, so the only free space is 64 KiB gaps,
    ///   3. write the ~1 MB photo, which must be split across the gaps,
    ///   4. delete the photo with the rest of the deleted set.
    /// Fillers are a repeating text pattern (no file signatures) and aren't listed in the manifest.
    func populate(_ root: URL, plan: [PlannedFile], fragment: Bool) throws -> [Manifest.File] {
        let fm = FileManager.default
        // Ask Spotlight to stay away, so it doesn't add its own files to the image.
        fm.createFile(atPath: root.appendingPathComponent(".metadata_never_index").path, contents: Data())

        var written: [Manifest.File] = []
        func write(_ path: String, _ sample: String, deleted: Bool, tags: [String] = []) throws {
            guard let bytes = samples[sample] else { return }  // e.g. HEIC encoder unavailable
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)  // non-atomic: no temp-file-and-rename leftovers
            written.append(.init(path: path, sample: sample, size: bytes.count, sha256: bytes.sha256Hex,
                                 deleted: deleted, tags: tags))
        }

        for f in plan { try write(f.path, f.sample, deleted: f.deleted, tags: f.tags) }
        sync()

        if fragment {
            let fillDir = root.appendingPathComponent("Fill")
            try fm.createDirectory(at: fillDir, withIntermediateDirectories: true)
            let filler = Data(String(repeating: "LAZARUS-FILLER-", count: 65536 / 15 + 1).utf8.prefix(65536))
            var fillers: [URL] = []
            for i in 0..<100_000 {
                let url = fillDir.appendingPathComponent(String(format: "fill-%05d.bin", i))
                do {
                    try filler.write(to: url)
                    fillers.append(url)
                } catch {
                    try? fm.removeItem(at: url)  // partial write at ENOSPC
                    break
                }
            }
            sync()
            for url in fillers.enumerated().filter({ $0.offset.isMultiple(of: 2) }).map(\.element) {
                try fm.removeItem(at: url)
            }
            sync()
            try write("DCIM/100LAZAR/IMG_0010.JPG", "photo-big.jpg", deleted: true, tags: ["fragmented"])
        }
        sync()

        for f in written where f.deleted {
            let url = root.appendingPathComponent(f.path)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        // Remove directories that now hold only deleted files (e.g. Trip/), so they're deleted too.
        for dir in Set(written.filter { $0.tags.contains("in-deleted-directory") }.map { ($0.path as NSString).deletingLastPathComponent }) {
            try? fm.removeItem(at: root.appendingPathComponent(dir))
        }
        sync()
        return written
    }
}

// MARK: - Image builders

/// A class so the cleanup path sees every device attached so far.
final class Builder {
    let out: URL
    let populator: Populator
    var attached: [String] = []

    init(out: URL, populator: Populator) {
        self.out = out
        self.populator = populator
    }

    /// Unpartitioned image: the filesystem starts at byte 0.
    func filesystemImage(name: String, label: String, filesystem: String, megabytes: Int,
                                  format: (String) throws -> Void) throws -> Manifest.Image {
        step("\(name): \(filesystem), \(megabytes) MB")
        let url = out.appendingPathComponent(name)
        try DiskImage.create(url, megabytes: megabytes)

        let dev = try DiskImage.attachUnmounted(url)
        attached.append(dev)
        try format(dev)
        try DiskImage.detach(dev)
        attached.removeAll { $0 == dev }

        // Mount outside the output folder: macOS won't mount into privacy-protected locations
        // such as ~/Documents or ~/Desktop ("no mountable file systems"), where repos often live.
        let mount = FileManager.default.temporaryDirectory
            .appendingPathComponent("lazarus-mnt-\(label)-\(ProcessInfo.processInfo.processIdentifier)")
        try DiskImage.attachMounted(url, at: mount)
        attached.append(mount.path)
        let files = try populator.populate(mount, plan: mainScenario, fragment: true)
        try DiskImage.detach(mount.path)
        attached.removeAll { $0 == mount.path }
        try? FileManager.default.removeItem(at: mount)

        let measured = try locate(files, in: url)
        return Manifest.Image(name: name, filesystem: filesystem, size: UInt64(megabytes) << 20, files: measured)
    }

    /// Partitioned image created with `diskutil partitionDisk`. `layout` is e.g.
    /// `["ExFAT", "LZGPTA", "24M", "JHFS+", "LZGPTB", "R"]`.
    func partitionedImage(name: String, scheme: String, megabytes: Int,
                                   layout: [(fs: String, label: String, size: String, manifestFS: String)]) throws -> Manifest.Image {
        step("\(name): \(scheme) with \(layout.map(\.manifestFS).joined(separator: " + "))")
        let url = out.appendingPathComponent(name)
        try DiskImage.create(url, megabytes: megabytes)
        let dev = try DiskImage.attachUnmounted(url)
        attached.append(dev)

        var args = ["partitionDisk", dev, "\(layout.count)", scheme]
        for p in layout { args += [p.fs, p.label, p.size] }
        try run("/usr/sbin/diskutil", args)

        var partitions: [Manifest.Partition] = []
        for (i, p) in layout.enumerated() {
            let part = "\(dev)s\(i + 1)"
            let info = try diskInfo(part)
            guard let mountPath = info["MountPoint"] as? String, !mountPath.isEmpty else {
                throw GeneratorError("\(part) did not mount after partitioning")
            }
            let files = try populator.populate(URL(fileURLWithPath: mountPath), plan: partitionScenario, fragment: false)
            partitions.append(.init(
                index: i + 1, filesystem: p.manifestFS,
                offset: (info["PartitionMapPartitionOffset"] as? NSNumber)?.uint64Value ?? 0,
                size: (info["Size"] as? NSNumber)?.uint64Value ?? (info["TotalSize"] as? NSNumber)?.uint64Value ?? 0,
                volumeName: p.label, files: files
            ))
        }
        try DiskImage.detach(dev)
        attached.removeAll { $0 == dev }
        for i in partitions.indices { partitions[i].files = try locate(partitions[i].files, in: url) }
        return Manifest.Image(name: name, filesystem: scheme, size: UInt64(megabytes) << 20, partitions: partitions)
    }

    /// Finds where each file's data ended up on the finished image (see `File.dataOffset`).
    private func locate(_ files: [Manifest.File], in image: URL) throws -> [Manifest.File] {
        let disk = try Data(contentsOf: image, options: .alwaysMapped)
        var firstOffset: [Data: Int] = [:]
        for o in stride(from: 0, through: disk.count - 512, by: 512) {
            let sector = disk.subdata(in: o..<o + 512)
            if firstOffset[sector] == nil { firstOffset[sector] = o }
        }
        return files.map { file in
            var f = file
            guard let bytes = populator.samples[file.sample], bytes.count >= 512,
                  let offset = firstOffset[bytes.prefix(512)]
            else { return f }  // tiny files may live inside metadata; leave unmeasured
            f.dataOffset = UInt64(offset)
            f.contiguous = offset + bytes.count <= disk.count && disk.subdata(in: offset..<offset + bytes.count) == bytes
            return f
        }
    }

    private func diskInfo(_ dev: String) throws -> [String: Any] {
        let xml = try run("/usr/sbin/diskutil", ["info", "-plist", dev])
        guard let plist = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? [String: Any] else {
            throw GeneratorError("Bad diskutil plist for \(dev)")
        }
        return plist
    }

    func cleanUp() {
        for target in attached.reversed() { try? DiskImage.detach(target) }
        attached.removeAll()
    }
}

// MARK: - Carving corpus

/// A raw image with no filesystem: samples sit at known offsets between noise and zero runs,
/// plus truncated files and decoy headers. This is the ground truth for the carving engine.
func carvingCorpus(name: String, in out: URL, samples: SampleFactory) throws -> (Manifest.Image, [Manifest.Decoy]) {
    step("\(name): carving corpus")
    var rng = SplitMix64(seed: 0xCA4E)
    var disk = Data(count: 64 * 1024)  // a zeroed "boot area"
    var placements: [Manifest.Placement] = []
    var decoys: [Manifest.Decoy] = []

    func pad(to alignment: Int) { disk.append(Data(count: (alignment - disk.count % alignment) % alignment)) }
    func gap(_ i: Int) {
        let blocks = Int(rng.next() % 8) + 1
        disk.append(i.isMultiple(of: 2) ? scrubbed(rng.bytes(blocks * 4096)) : Data(count: blocks * 4096))
    }
    func place(_ sampleName: String, truncateTo fraction: Double? = nil, alignment: Int = 4096) {
        guard let bytes = samples.data[sampleName] else { return }
        pad(to: alignment)
        let slice = fraction.map { bytes.prefix(Int(Double(bytes.count) * $0)) } ?? bytes[...]
        placements.append(.init(sample: sampleName, offset: UInt64(disk.count), length: slice.count,
                                sha256: Data(slice).sha256Hex, truncated: fraction != nil))
        disk.append(slice)
    }
    func decoy(_ header: [UInt8], looksLike: String) {
        pad(to: 4096)
        decoys.append(.init(image: name, offset: UInt64(disk.count), looksLike: looksLike))
        disk.append(contentsOf: header)
        disk.append(scrubbed(rng.bytes(4096 - header.count)))
    }

    let order = ["photo-1.jpg", "photo-2.jpg", "trip-1.jpg", "photo-4.heic", "report.pdf", "letter.docx",
                 "budget.xlsx", "bundle.zip", "clip.mp4", "clip.mov", "canon.cr2", "nikon.nef", "sony.arw",
                 "adobe.dng", "canon.cr3"]
    for (i, s) in order.enumerated() {
        place(s)
        gap(i)
    }
    // Only sector-aligned (not cluster-aligned): carvers must not assume 4 KiB alignment.
    disk.append(Data(count: 512))
    place("photo-3.png", alignment: 512)
    gap(1)

    place("photo-big.jpg", truncateTo: 0.4)  // overwritten tail: header found, end missing
    gap(0)
    place("bundle.zip", truncateTo: 0.5)  // ZIP without its central directory
    gap(1)

    decoy([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00], looksLike: "jpeg")
    decoy([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x58, 0x58, 0x58, 0x58], looksLike: "png")
    decoy(Array("%PDF-1.7\n".utf8), looksLike: "pdf")
    decoy([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00], looksLike: "zip")
    decoy([0xFF, 0xFF, 0xFF, 0xF0] + Array("ftypisom".utf8), looksLike: "mp4")
    decoy(Array("II".utf8) + [0x2A, 0x00, 0xFF, 0xFF, 0xFF, 0x7F], looksLike: "tiff")

    pad(to: 1 << 20)
    disk.append(Data(count: 1 << 20))  // trailing free space
    try disk.write(to: out.appendingPathComponent(name))
    return (Manifest.Image(name: name, filesystem: "raw", size: UInt64(disk.count), placements: placements), decoys)
}

/// Removes accidental file signatures from random filler so the only headers in the corpus are
/// the ones listed in the manifest.
func scrubbed(_ data: Data) -> Data {
    var bytes = [UInt8](data)
    let patterns: [[UInt8]] = [[0xFF, 0xD8], [0x89, 0x50], [0x25, 0x50], [0x50, 0x4B], [0x49, 0x49], [0x4D, 0x4D],
                               Array("ftyp".utf8), Array("moov".utf8), Array("mdat".utf8)]
    var i = 0
    while i < bytes.count {
        for p in patterns where i + p.count <= bytes.count && Array(bytes[i..<i + p.count]) == p {
            bytes[i] ^= 0x01
        }
        i += 1
    }
    return Data(bytes)
}

// MARK: - Main

let args = CommandLine.arguments.dropFirst()
guard let outPath = args.first else {
    print("usage: TestImageGenerator <output-dir> [--only exfat,fat32,hfs,apfs,gpt,mbr,carve]")
    exit(2)
}
let only: Set<String>? = args.firstIndex(of: "--only").flatMap { i in
    args.index(after: i) < args.endIndex ? Set(args[args.index(after: i)].split(separator: ",").map(String.init)) : nil
}
func wanted(_ key: String) -> Bool { only?.contains(key) ?? true }

let out = URL(fileURLWithPath: outPath, isDirectory: true).standardizedFileURL
let samplesDir = out.appendingPathComponent("samples")
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: samplesDir, withIntermediateDirectories: true)

var builder: Builder?
do {
    step("Generating sample files")
    var factory = SampleFactory(outputDir: samplesDir)
    try factory.makeAll()
    print("    \(factory.samples.count) samples, \(factory.samples.reduce(0) { $0 + $1.size } / 1024) KiB")

    let b = Builder(out: out, populator: Populator(samples: factory.data))
    builder = b
    var images: [Manifest.Image] = []
    var decoys: [Manifest.Decoy] = []

    if wanted("exfat") {
        images.append(try b.filesystemImage(name: "exfat.img", label: "LZEXFAT", filesystem: "exFAT", megabytes: 16) {
            try run("/sbin/newfs_exfat", ["-v", "LZEXFAT", $0])
        })
    }
    if wanted("fat32") {
        // 512-byte clusters keep FAT32 valid (≥ 65,525 clusters) at a small size.
        images.append(try b.filesystemImage(name: "fat32.img", label: "LZFAT32", filesystem: "FAT32", megabytes: 40) {
            try run("/sbin/newfs_msdos", ["-F", "32", "-c", "1", "-v", "LZFAT32", $0])
        })
    }
    if wanted("hfs") {
        images.append(try b.filesystemImage(name: "hfsplus.img", label: "LZHFS", filesystem: "HFS+", megabytes: 16) {
            try run("/sbin/newfs_hfs", ["-J", "-v", "LZHFS", $0])
        })
    }
    if wanted("apfs") {
        images.append(try b.filesystemImage(name: "apfs.img", label: "LZAPFS", filesystem: "APFS", megabytes: 32) {
            try run("/sbin/newfs_apfs", ["-v", "LZAPFS", $0])
        })
    }
    if wanted("gpt") {
        images.append(try b.partitionedImage(name: "gpt.img", scheme: "GPT", megabytes: 64, layout: [
            ("ExFAT", "LZGPTA", "24M", "exFAT"),
            ("JHFS+", "LZGPTB", "R", "HFS+"),
        ]))
    }
    if wanted("mbr") {
        // SD-card style: MBR with a single FAT32 partition.
        images.append(try b.partitionedImage(name: "mbr.img", scheme: "MBR", megabytes: 48, layout: [
            ("MS-DOS FAT32", "LZSDCARD", "R", "FAT32"),
        ]))
    }
    if wanted("carve") {
        let (image, d) = try carvingCorpus(name: "carve.img", in: out, samples: factory)
        images.append(image)
        decoys = d
    }
    // NTFS: macOS can't create NTFS without third-party tools (mkntfs + a FUSE ntfs-3g mount), so
    // there is no generated NTFS image. NTFS parser tests use a separate fixture (milestone 7).

    var manifest = Manifest(generatorHost: ProcessInfo.processInfo.operatingSystemVersionString,
                            samples: factory.samples, images: images)
    manifest.decoys = decoys
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(manifest).write(to: out.appendingPathComponent(Manifest.fileName))
    step("Wrote \(images.count) images and \(Manifest.fileName) to \(out.path)")
} catch {
    builder?.cleanUp()
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
