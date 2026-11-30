import Foundation
import Testing
@testable import DiskAccess

// Fixtures mirror real `DADiskCopyDescription` / IORegistry output captured on an Apple Silicon Mac.

private func disk(
    _ name: String, whole: Bool = false, parent: String? = nil, size: UInt64 = 1_000_000,
    content: String? = nil, mediaName: String? = nil,
    volumeName: String? = nil, kind: String? = nil, type: String? = nil, mounted: String? = nil,
    isInternal: Bool? = false, proto: String? = "USB", vendor: String? = nil, model: String? = nil,
    medium: MediumType = .unknown, trim: TrimStatus = .unknown
) -> RawDiskInfo {
    var d = RawDiskInfo(bsdName: name, isWhole: whole)
    d.size = size
    d.mediaContent = content
    d.mediaName = mediaName
    d.volumeName = volumeName
    d.volumeKind = kind
    d.volumeType = type
    d.volumePath = mounted.map { URL(fileURLWithPath: $0, isDirectory: true) }
    d.deviceInternal = isInternal
    d.deviceProtocol = proto
    d.deviceVendor = vendor
    d.deviceModel = model
    d.registry = RegistryInfo(parentBSDName: parent, medium: medium, trim: trim)
    return d
}

/// Internal boot SSD: disk0 → disk0s2 → disk3 (container) → disk3s1 (+ snapshot) / disk3s5.
private let bootDisk: [RawDiskInfo] = [
    disk("disk0", whole: true, content: "GUID_partition_scheme", isInternal: true, proto: "Apple Fabric",
         model: "APPLE SSD AP1024Z", medium: .ssd, trim: .enabled),
    disk("disk0s1", parent: "disk0", content: PartitionTypes.apfsISC, isInternal: true, proto: "Apple Fabric"),
    disk("disk0s2", parent: "disk0", content: PartitionTypes.apfsContainer, mediaName: "Container",
         isInternal: true, proto: "Apple Fabric"),
    disk("disk3", whole: true, parent: "disk0s2", content: PartitionTypes.apfsContainerScheme,
         isInternal: true, proto: "Apple Fabric"),
    disk("disk3s1", parent: "disk3", content: PartitionTypes.apfsVolume, volumeName: "Macintosh HD",
         kind: "apfs", type: "APFS", isInternal: true, proto: "Apple Fabric"),
    disk("disk3s1s1", parent: "disk3s1", content: PartitionTypes.apfsVolume, volumeName: "Macintosh HD",
         kind: "apfs", mounted: "/", isInternal: true, proto: "Apple Fabric"),
    disk("disk3s5", parent: "disk3", content: PartitionTypes.apfsVolume, volumeName: "Data",
         kind: "apfs", mounted: "/System/Volumes/Data", isInternal: true, proto: "Apple Fabric"),
]

/// Mounted .dmg: disk4 → disk4s1 (EFI) / disk4s2 → disk5 → disk5s1.
private let diskImage: [RawDiskInfo] = [
    disk("disk4", whole: true, content: "GUID_partition_scheme", mediaName: "Apple Disk Image Media",
         isInternal: nil, proto: "Virtual Interface", vendor: "Apple", model: "Disk Image", trim: .enabled),
    disk("disk4s1", parent: "disk4", content: PartitionTypes.efi, mediaName: "EFI System Partition",
         kind: "msdos", type: "MS-DOS (FAT32)", isInternal: nil, proto: "Virtual Interface", model: "Disk Image"),
    disk("disk4s2", parent: "disk4", content: PartitionTypes.apfsContainer, mediaName: "disk image",
         isInternal: nil, proto: "Virtual Interface", model: "Disk Image"),
    disk("disk5", whole: true, parent: "disk4s2", content: PartitionTypes.apfsContainerScheme,
         isInternal: nil, proto: "Virtual Interface", model: "Disk Image"),
    disk("disk5s1", parent: "disk5", content: PartitionTypes.apfsVolume, volumeName: "oMLX",
         kind: "apfs", type: "APFS", mounted: "/Volumes/oMLX", isInternal: nil, proto: "Virtual Interface",
         model: "Disk Image"),
]

/// USB SSD, GPT with EFI + exFAT, partitions numbered past 9 to exercise natural sorting.
private let usbSSD: [RawDiskInfo] = [
    disk("disk6", whole: true, size: 1_000_204_886_016, content: "GUID_partition_scheme",
         vendor: "Samsung", model: "Samsung PSSD T7", medium: .ssd, trim: .enabled),
    disk("disk6s10", parent: "disk6", content: PartitionTypes.microsoftBasicData, volumeName: "Archive",
         kind: "exfat", type: "ExFAT"),
    disk("disk6s2", parent: "disk6", content: PartitionTypes.microsoftBasicData, volumeName: "PHOTOS",
         kind: "exfat", type: "ExFAT", mounted: "/Volumes/PHOTOS"),
    disk("disk6s1", parent: "disk6", content: PartitionTypes.efi, mediaName: "EFI System Partition"),
]

/// Unpartitioned ("superfloppy") FAT32 USB stick.
private let usbStick: [RawDiskInfo] = [
    disk("disk7", whole: true, size: 16_000_000_000, volumeName: "NO NAME", kind: "msdos",
         type: "MS-DOS (FAT32)", vendor: "SanDisk", model: "Cruzer Blade"),
]

private let everything = bootDisk + diskImage + usbSSD + usbStick

private func build(_ infos: [RawDiskInfo] = everything) -> DriveCatalog {
    DriveCatalogBuilder.build(from: infos.shuffled(), bootVolumeBSDName: "disk3s1s1")
}

@Suite("Drive catalog")
struct DriveCatalogTests {
    @Test func onlyPhysicalRootsBecomeDrives() {
        let ids = build().drives.map(\.id)
        #expect(ids == ["disk6", "disk7", "disk0", "disk4"])  // external, internal, disk images
    }

    @Test func bootDiskIsDetectedThroughAPFSContainerAndAlwaysHidden() {
        let catalog = build()
        #expect(catalog.drives.first { $0.id == "disk0" }?.isBootDisk == true)
        let all = DriveFilter(showInternal: true, showDiskImages: true)
        #expect(!catalog.visibleDrives(all).contains { $0.id == "disk0" })
        #expect(catalog.hiddenCount(DriveFilter(), category: .internal) == 0)
    }

    @Test func defaultFilterShowsExternalOnly() {
        let catalog = build()
        #expect(catalog.visibleDrives(DriveFilter()).map(\.id) == ["disk6", "disk7"])
        #expect(catalog.hiddenCount(DriveFilter(), category: .diskImage) == 1)
        #expect(catalog.visibleDrives(DriveFilter(showDiskImages: true)).map(\.id) == ["disk6", "disk7", "disk4"])
    }

    @Test func apfsContainerIsFlattenedUnderPhysicalStore() throws {
        let image = try #require(build().drives.first { $0.id == "disk4" })
        #expect(image.connection == .diskImage)
        #expect(image.category == .diskImage)
        #expect(image.displayName == "oMLX")
        #expect(image.trimRisk == .none)
        #expect(image.volumes.map(\.bsdName) == ["disk4s1", "disk4s2"])

        let efi = image.volumes[0]
        #expect(efi.isSystemPartition)
        #expect(efi.filesystem == .fat32)

        let container = image.volumes[1]
        #expect(container.role == .apfsContainer)
        #expect(container.displayName == "APFS Container")
        #expect(!container.supportsQuickScan, "APFS quick scan isn't implemented yet")
        #expect(container.children?.map(\.bsdName) == ["disk5s1"])
        #expect(container.children?.first?.role == .apfsVolume)
        #expect(container.children?.first?.mountPoint?.path == "/Volumes/oMLX")
    }

    @Test func snapshotsAreNotListed() throws {
        let boot = try #require(build().drives.first { $0.id == "disk0" })
        #expect(!boot.allVolumes.contains { $0.bsdName == "disk3s1s1" })
        #expect(boot.allVolumes.contains { $0.bsdName == "disk3s5" })
    }

    @Test func partitionsAreNaturallySorted() throws {
        let ssd = try #require(build().drives.first { $0.id == "disk6" })
        #expect(ssd.volumes.map(\.bsdName) == ["disk6s1", "disk6s2", "disk6s10"])
        #expect(ssd.partitionScheme == .guid)
        #expect(ssd.displayName == "Samsung PSSD T7")
        #expect(ssd.filesystemSummary == ["exFAT"])
        #expect(ssd.trimRisk == .likely)
    }

    @Test func unpartitionedDiskExposesWholeDiskVolume() throws {
        let stick = try #require(build().drives.first { $0.id == "disk7" })
        #expect(stick.partitionScheme == PartitionScheme.none)
        #expect(stick.volumes.count == 1)
        #expect(stick.volumes[0].role == .wholeDisk)
        #expect(stick.volumes[0].filesystem == .fat32)
        #expect(stick.displayName == "SanDisk Cruzer Blade")
        #expect(stick.rawDevicePath == "/dev/rdisk7")
    }

    @Test func orphanedChildrenDoNotCreateDrives() {
        // A container arrives before its partition (DiskArbitration event ordering).
        let partial = [diskImage[3], diskImage[4]]
        #expect(DriveCatalogBuilder.build(from: partial, bootVolumeBSDName: nil).drives.isEmpty)
    }

    @Test func physicalRootFallsBackToWholeDiskName() {
        let byName = Dictionary(uniqueKeysWithValues: bootDisk.filter { $0.bsdName != "disk3s1s1" }.map { ($0.bsdName, $0) })
        #expect(DriveCatalogBuilder.physicalRoot(of: "disk3s1s1", in: byName) == "disk0")
        #expect(DriveCatalogBuilder.physicalRoot(of: "disk99", in: byName) == nil)
    }
}

@Suite("Classification")
struct ClassificationTests {
    @Test(arguments: [
        ("exfat", "ExFAT", nil, FilesystemType.exFAT),
        ("msdos", "MS-DOS (FAT32)", nil, .fat32),
        ("msdos", "MS-DOS (FAT16)", nil, .fat16),
        ("msdos", "MS-DOS (FAT12)", nil, .fat12),
        ("msdos", nil, "DOS_FAT_32", .fat32),
        ("msdos", nil, nil, .fat),
        ("apfs", "APFS (Encrypted)", nil, .apfs),
        ("hfs", "Mac OS Extended (Journaled)", nil, .hfsPlus),
        ("ntfs", "Windows NT Filesystem (NTFS)", nil, .ntfs),
        ("ufsd_NTFS", nil, nil, .ntfs),
        ("ext4", nil, nil, .other("ext4")),
        (nil, nil, PartitionTypes.apfsContainer, .apfs),
        (nil, nil, "Apple_HFS", .hfsPlus),
        (nil, nil, "Windows_FAT_32", .fat32),
        (nil, nil, PartitionTypes.microsoftBasicData, .unknown),
        (nil, nil, nil, .unknown),
    ] as [(String?, String?, String?, FilesystemType)])
    func filesystemDetection(kind: String?, type: String?, content: String?, expected: FilesystemType) {
        #expect(FilesystemType.detect(volumeKind: kind, volumeType: type, mediaContent: content) == expected)
    }

    @Test func connectionDetection() {
        #expect(ConnectionType.detect(protocol: "USB", model: "T7", isInternal: false) == .usb)
        #expect(ConnectionType.detect(protocol: "Thunderbolt", model: nil, isInternal: false) == .thunderbolt)
        #expect(ConnectionType.detect(protocol: "PCI-Express", model: nil, isInternal: false) == .thunderbolt)
        #expect(ConnectionType.detect(protocol: "PCI-Express", model: nil, isInternal: true) == .internal)
        #expect(ConnectionType.detect(protocol: "Apple Fabric", model: nil, isInternal: true) == .internal)
        #expect(ConnectionType.detect(protocol: "Secure Digital", model: nil, isInternal: false) == .sdCard)
        #expect(ConnectionType.detect(protocol: "Virtual Interface", model: "Disk Image", isInternal: false) == .diskImage)
        #expect(ConnectionType.detect(protocol: "SATA", model: nil, isInternal: false) == .sata)
        #expect(ConnectionType.detect(protocol: nil, model: nil, isInternal: false) == .other)
    }

    @Test func trimRisk() {
        #expect(TrimRisk.assess(medium: .ssd, trim: .enabled, connection: .usb) == .likely)
        #expect(TrimRisk.assess(medium: .flash, trim: .enabled, connection: .sdCard) == .likely)
        #expect(TrimRisk.assess(medium: .ssd, trim: .unknown, connection: .usb) == .possible)
        #expect(TrimRisk.assess(medium: .unknown, trim: .enabled, connection: .usb) == .possible)
        #expect(TrimRisk.assess(medium: .ssd, trim: .disabled, connection: .usb) == .none)
        #expect(TrimRisk.assess(medium: .hdd, trim: .enabled, connection: .usb) == .none)
        #expect(TrimRisk.assess(medium: .unknown, trim: .unknown, connection: .usb) == .none)
        #expect(TrimRisk.assess(medium: .ssd, trim: .enabled, connection: .diskImage) == .none)
    }

    @Test func sdCardsWithUnknownMediumAreTreatedAsFlash() throws {
        let card = disk("disk8", whole: true, content: "FDisk_partition_scheme", proto: "Secure Digital")
        let drive = try #require(DriveCatalogBuilder.build(from: [card], bootVolumeBSDName: nil).drives.first)
        #expect(drive.medium == .flash)
        #expect(drive.partitionScheme == .mbr)
    }
}

@Suite("DiskArbitration parsing")
struct DescriptionParsingTests {
    @Test func parsesCapturedDescription() throws {
        // Captured from `DADiskCopyDescription` for an APFS volume inside a mounted disk image.
        let description: [String: Any] = [
            "DAMediaBSDName": "disk5s1",
            "DAMediaWhole": NSNumber(value: false),
            "DAMediaLeaf": NSNumber(value: true),
            "DAMediaSize": NSNumber(value: 2_390_757_376 as UInt64),
            "DAMediaBlockSize": NSNumber(value: 4096),
            "DAMediaContent": "41504653-0000-11AA-AA11-00306543ECAC",
            "DAMediaName": "oMLX",
            "DAMediaRemovable": NSNumber(value: true),
            "DAMediaEjectable": NSNumber(value: true),
            "DAMediaWritable": NSNumber(value: false),
            "DAVolumeKind": "apfs",
            "DAVolumeName": "oMLX",
            "DAVolumeType": "APFS",
            "DAVolumePath": URL(fileURLWithPath: "/Volumes/oMLX", isDirectory: true),
            "DAVolumeNetwork": NSNumber(value: false),
            "DADeviceModel": "Disk Image",
            "DADeviceProtocol": "Virtual Interface",
            "DADeviceVendor": "Apple ",
        ]
        let info = try #require(RawDiskInfo(description: description, registry: RegistryInfo(parentBSDName: "disk5")))
        #expect(info.bsdName == "disk5s1")
        #expect(!info.isWhole)
        #expect(info.isLeaf)
        #expect(info.size == 2_390_757_376)
        #expect(info.blockSize == 4096)
        #expect(info.volumeKind == "apfs")
        #expect(info.volumePath?.path == "/Volumes/oMLX")
        #expect(info.deviceInternal == nil)
        #expect(info.deviceVendor == "Apple")  // trimmed
        #expect(!info.isWritable)
        #expect(info.parentBSDName == "disk5")
    }

    @Test func rejectsDescriptionsWithoutBSDName() {
        #expect(RawDiskInfo(description: ["DAVolumeNetwork": NSNumber(value: true)], registry: .unknown) == nil)
    }
}

@Suite("Live system", .tags(.integration))
struct LiveWatcherTests {
    @Test(.timeLimit(.minutes(1)))
    func watcherPublishesCatalogContainingBootDisk() async throws {
        var iterator = DriveWatcher(debounce: .milliseconds(50)).catalogs().makeAsyncIterator()
        let catalog = try #require(await iterator.next())
        #expect(catalog.drives.contains { $0.isBootDisk })
        #expect(catalog.visibleDrives(DriveFilter(showInternal: true, showDiskImages: true)).allSatisfy { !$0.isBootDisk })
    }
}

extension Tag {
    @Tag static var integration: Self
}
