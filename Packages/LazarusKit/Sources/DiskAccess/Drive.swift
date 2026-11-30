import Foundation

// MARK: - Drive

/// A physical (or disk-image) whole disk, with its partitions and volumes.
public struct Drive: Identifiable, Hashable, Sendable {
    /// BSD name of the whole disk, e.g. `disk4`.
    public var id: String { bsdName }

    public let bsdName: String
    public let displayName: String
    public let vendor: String?
    public let model: String?
    public let capacity: UInt64
    public let blockSize: UInt64
    public let connection: ConnectionType
    public let medium: MediumType
    public let trim: TrimStatus
    public let isInternal: Bool
    public let isRemovable: Bool
    public let isEjectable: Bool
    public let isWritable: Bool
    /// True when this disk hosts the running system's root volume. Never offered for scanning.
    public let isBootDisk: Bool
    public let partitionScheme: PartitionScheme
    /// Top-level partitions (APFS containers are flattened so their volumes are children of the
    /// physical-store partition). For an unpartitioned disk, a single `.wholeDisk` entry.
    public let volumes: [DriveVolume]

    public var devicePath: String { "/dev/\(bsdName)" }
    /// Character ("raw") device, which bypasses the buffer cache. Scans read from this.
    public var rawDevicePath: String { "/dev/r\(bsdName)" }

    public var category: DriveCategory {
        if connection == .diskImage { return .diskImage }
        return isInternal ? .internal : .external
    }

    /// Every volume in the tree, depth-first.
    public var allVolumes: [DriveVolume] {
        volumes.flatMap { [$0] + ($0.children.map(Self.flatten) ?? []) }
    }

    private static func flatten(_ vs: [DriveVolume]) -> [DriveVolume] {
        vs.flatMap { [$0] + ($0.children.map(flatten) ?? []) }
    }

    /// Distinct user-facing filesystem names on this drive, skipping system partitions.
    public var filesystemSummary: [String] {
        var seen = Set<String>()
        return allVolumes
            .filter { !$0.isSystemPartition && $0.role != .apfsContainer && $0.filesystem != .unknown }
            .map(\.filesystem.displayName)
            .filter { seen.insert($0).inserted }
    }

    /// How likely TRIM has already erased deleted data on this drive.
    public var trimRisk: TrimRisk {
        TrimRisk.assess(medium: medium, trim: trim, connection: connection)
    }
}

public enum DriveCategory: Int, CaseIterable, Sendable, Comparable {
    case external, `internal`, diskImage

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

// MARK: - Volume

public struct DriveVolume: Identifiable, Hashable, Sendable {
    public enum Role: String, Hashable, Sendable {
        /// Filesystem written directly to the whole disk (no partition table).
        case wholeDisk
        case partition
        /// Partition that acts as an APFS container's physical store.
        case apfsContainer
        case apfsVolume
    }

    public var id: String { bsdName }

    public let bsdName: String
    public let role: Role
    public let name: String?
    public let filesystem: FilesystemType
    /// DiskArbitration's human description, e.g. "MS-DOS (FAT32)".
    public let filesystemDescription: String?
    /// Human-readable partition type, e.g. "Microsoft Basic Data".
    public let partitionType: String?
    public let isSystemPartition: Bool
    public let size: UInt64
    public let mountPoint: URL?
    public let isEncrypted: Bool
    /// `nil` for leaves, so the value can be used with SwiftUI's hierarchical `List`/`Table`.
    public let children: [DriveVolume]?

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        switch role {
        case .apfsContainer: return "APFS Container"
        default: return "Untitled"
        }
    }

    public var supportsQuickScan: Bool { filesystem.supportsQuickScan && role != .apfsVolume }
}

// MARK: - Enumerations

public enum ConnectionType: String, Hashable, Sendable, Codable {
    case usb, thunderbolt, sdCard, firewire, sata, `internal`, diskImage, other

    public var displayName: String {
        switch self {
        case .usb: "USB"
        case .thunderbolt: "Thunderbolt"
        case .sdCard: "SD Card"
        case .firewire: "FireWire"
        case .sata: "SATA"
        case .internal: "Internal"
        case .diskImage: "Disk Image"
        case .other: "Other"
        }
    }

    /// Maps DiskArbitration's `DADeviceProtocol` (plus context) to a connection type.
    static func detect(protocol proto: String?, model: String?, isInternal: Bool) -> ConnectionType {
        if model == "Disk Image" { return .diskImage }
        switch proto?.lowercased() {
        case "usb": return .usb
        case "thunderbolt": return .thunderbolt
        case "virtual interface": return .diskImage
        case "secure digital", "sd": return .sdCard
        case "firewire": return .firewire
        case "apple fabric": return .internal
        case "sata", "ata", "serial ata": return isInternal ? .internal : .sata
        // A Mac's external PCIe/NVMe storage is connected over Thunderbolt.
        case "pci", "pci-express", "pcie", "nvme", "nvme-of": return isInternal ? .internal : .thunderbolt
        default: return isInternal ? .internal : .other
        }
    }
}

public enum MediumType: String, Hashable, Sendable, Codable {
    case ssd, hdd, flash, unknown

    public var displayName: String {
        switch self {
        case .ssd: "SSD"
        case .hdd: "Hard Disk"
        case .flash: "Flash"
        case .unknown: "Unknown"
        }
    }
}

public enum TrimStatus: String, Hashable, Sendable, Codable {
    case enabled, disabled, unknown
}

public enum TrimRisk: Hashable, Sendable {
    /// Rotational media, a disk image, or TRIM is off.
    case none
    /// Flash storage, but we can't tell if TRIM is active (or TRIM on unknown media).
    case possible
    /// SSD/flash with TRIM enabled. Deleted data is probably already gone.
    case likely

    static func assess(medium: MediumType, trim: TrimStatus, connection: ConnectionType) -> TrimRisk {
        if connection == .diskImage { return .none }
        switch (medium, trim) {
        case (.hdd, _), (_, .disabled): return .none
        case (.ssd, .enabled), (.flash, .enabled): return .likely
        case (.ssd, .unknown), (.flash, .unknown), (.unknown, .enabled): return .possible
        case (.unknown, .unknown): return .none
        }
    }
}

public enum PartitionScheme: String, Hashable, Sendable, Codable {
    case guid, mbr, apple, none, unknown

    public var displayName: String {
        switch self {
        case .guid: "GUID Partition Map"
        case .mbr: "Master Boot Record"
        case .apple: "Apple Partition Map"
        case .none: "None (unpartitioned)"
        case .unknown: "Unknown"
        }
    }

    static func detect(content: String?, hasWholeDiskVolume: Bool) -> PartitionScheme {
        switch content {
        case "GUID_partition_scheme": .guid
        case "FDisk_partition_scheme": .mbr
        case "Apple_partition_scheme": .apple
        default: hasWholeDiskVolume ? .none : .unknown
        }
    }
}

// MARK: - Catalog

/// A consistent snapshot of every disk the system knows about.
public struct DriveCatalog: Hashable, Sendable {
    public let drives: [Drive]

    public init(drives: [Drive]) { self.drives = drives }

    /// Drives the user should see. The boot disk is never included.
    public func visibleDrives(_ filter: DriveFilter) -> [Drive] {
        drives.filter { filter.includes($0) }
    }

    /// Non-boot drives hidden by `filter`, per category, so the UI can offer to reveal them.
    public func hiddenCount(_ filter: DriveFilter, category: DriveCategory) -> Int {
        drives.filter { !$0.isBootDisk && $0.category == category && !filter.includes($0) }.count
    }
}

public struct DriveFilter: Hashable, Sendable {
    public var showInternal: Bool
    public var showDiskImages: Bool

    public init(showInternal: Bool = false, showDiskImages: Bool = false) {
        self.showInternal = showInternal
        self.showDiskImages = showDiskImages
    }

    public func includes(_ drive: Drive) -> Bool {
        guard !drive.isBootDisk else { return false }
        switch drive.category {
        case .external: return true
        case .internal: return showInternal
        case .diskImage: return showDiskImages
        }
    }
}
