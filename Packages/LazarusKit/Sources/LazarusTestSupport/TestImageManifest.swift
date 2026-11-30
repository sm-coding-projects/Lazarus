import Foundation

// The manifest written by `scripts/make-test-images.sh` and read by the tests.
//
// This file is compiled into both the generator (scripts/TestImageGenerator) and the
// LazarusTestSupport target, so the two can never disagree about the format.

public struct TestImageManifest: Codable, Sendable {
    public static let fileName = "manifest.json"
    public static let currentVersion = 1

    public var version: Int
    public var generatorHost: String
    /// Every sample file the generator produced, by name (e.g. "photo-1.jpg").
    public var samples: [Sample]
    public var images: [Image]

    public init(version: Int = currentVersion, generatorHost: String, samples: [Sample], images: [Image]) {
        self.version = version
        self.generatorHost = generatorHost
        self.samples = samples
        self.images = images
    }

    public func sample(named name: String) -> Sample? { samples.first { $0.name == name } }
    public func image(named name: String) -> Image? { images.first { $0.name == name } }

    public struct Sample: Codable, Sendable, Hashable {
        public var name: String
        /// Carving format identifier: "jpeg", "png", "heic", "mp4", "mov", "pdf", "docx", "xlsx",
        /// "zip", "cr2", "cr3", "nef", "arw", "dng", "txt", "bin".
        public var format: String
        public var size: Int
        public var sha256: String
        /// True when the bytes are structurally valid but hand-assembled rather than written by a
        /// real encoder (RAW formats). Real-world variations aren't covered by these.
        public var synthetic: Bool

        public init(name: String, format: String, size: Int, sha256: String, synthetic: Bool) {
            self.name = name; self.format = format; self.size = size; self.sha256 = sha256; self.synthetic = synthetic
        }
    }

    public struct Image: Codable, Sendable, Hashable {
        /// File name inside the generated directory, e.g. "exfat.img".
        public var name: String
        /// "exFAT", "FAT32", "HFS+", "APFS", "NTFS", "GPT", or "raw" (carving corpus).
        public var filesystem: String
        public var size: UInt64
        /// Present for partitioned images.
        public var partitions: [Partition]
        /// Files written through the mounted filesystem (filesystem images only).
        public var files: [File]
        /// Samples placed at known offsets (carving corpus only).
        public var placements: [Placement]

        public init(name: String, filesystem: String, size: UInt64, partitions: [Partition] = [],
                    files: [File] = [], placements: [Placement] = []) {
            self.name = name; self.filesystem = filesystem; self.size = size
            self.partitions = partitions; self.files = files; self.placements = placements
        }

        public var deletedFiles: [File] { files.filter(\.deleted) }
        public var liveFiles: [File] { files.filter { !$0.deleted } }
    }

    public struct Partition: Codable, Sendable, Hashable {
        public var index: Int
        public var filesystem: String
        public var offset: UInt64
        public var size: UInt64
        public var volumeName: String
        public var files: [File]

        public init(index: Int, filesystem: String, offset: UInt64, size: UInt64, volumeName: String, files: [File]) {
            self.index = index; self.filesystem = filesystem; self.offset = offset; self.size = size
            self.volumeName = volumeName; self.files = files
        }
    }

    public struct File: Codable, Sendable, Hashable {
        /// Path relative to the volume root, "/"-separated, e.g. "DCIM/100LAZAR/IMG_0002.JPG".
        public var path: String
        /// Name of the `Sample` whose bytes this file holds.
        public var sample: String
        public var size: Int
        public var sha256: String
        public var deleted: Bool
        /// Free-form scenario notes, e.g. "fragmented", "in-deleted-directory", "long-unicode-name".
        public var tags: [String]
        /// Measured after the image was built: byte offset (from the start of the image) of the first
        /// sector holding this file's first 512 bytes, or `nil` if that sector was overwritten (e.g.
        /// the allocator reused the clusters of a deleted file).
        public var dataOffset: UInt64?
        /// Measured: the whole file is stored contiguously at `dataOffset`. `false` with a non-nil
        /// `dataOffset` means fragmented (or partly overwritten).
        public var contiguous: Bool?

        /// Whether a correct recovery can reproduce the file byte for byte from a single extent.
        public var recoverableAsSingleExtent: Bool { dataOffset != nil && contiguous == true }

        public init(path: String, sample: String, size: Int, sha256: String, deleted: Bool, tags: [String] = []) {
            self.path = path; self.sample = sample; self.size = size; self.sha256 = sha256
            self.deleted = deleted; self.tags = tags
        }
    }

    public struct Placement: Codable, Sendable, Hashable {
        public var sample: String
        public var offset: UInt64
        /// Bytes actually present (shorter than the sample when `truncated`).
        public var length: Int
        public var sha256: String
        /// Only the start of the sample was written; the carver should find it but can't complete it.
        public var truncated: Bool

        public init(sample: String, offset: UInt64, length: Int, sha256: String, truncated: Bool) {
            self.sample = sample; self.offset = offset; self.length = length; self.sha256 = sha256; self.truncated = truncated
        }
    }

    /// Byte sequences in the carving corpus that look like file headers but aren't files.
    /// A carver must not report a recoverable file at these offsets.
    public var decoys: [Decoy] = []

    public struct Decoy: Codable, Sendable, Hashable {
        public var image: String
        public var offset: UInt64
        public var looksLike: String

        public init(image: String, offset: UInt64, looksLike: String) {
            self.image = image; self.offset = offset; self.looksLike = looksLike
        }
    }
}
