import Foundation

public enum FilesystemType: Hashable, Sendable, Codable {
    case exFAT
    case fat32, fat16, fat12
    /// FAT whose width DiskArbitration didn't report.
    case fat
    case apfs
    case hfsPlus
    case ntfs
    case other(String)
    case unknown

    public var displayName: String {
        switch self {
        case .exFAT: "exFAT"
        case .fat32: "FAT32"
        case .fat16: "FAT16"
        case .fat12: "FAT12"
        case .fat: "FAT"
        case .apfs: "APFS"
        case .hfsPlus: "HFS+"
        case .ntfs: "NTFS"
        case .other(let kind): kind
        case .unknown: "Unknown"
        }
    }

    /// Filesystems quick scan can parse metadata for. NTFS, HFS+ and APFS are planned; until then
    /// deep scan covers them.
    public var supportsQuickScan: Bool {
        switch self {
        case .exFAT, .fat32, .fat16, .fat12, .fat: true
        case .apfs, .hfsPlus, .ntfs, .other, .unknown: false
        }
    }

    /// Works out the filesystem from DiskArbitration's `DAVolumeKind` / `DAVolumeType`, falling back
    /// to the partition type when macOS hasn't recognised the volume.
    static func detect(volumeKind: String?, volumeType: String?, mediaContent: String?) -> FilesystemType {
        if let kind = volumeKind?.lowercased(), !kind.isEmpty {
            let type = volumeType?.uppercased() ?? ""
            switch kind {
            case "exfat": return .exFAT
            case "msdos":
                if type.contains("FAT32") { return .fat32 }
                if type.contains("FAT16") { return .fat16 }
                if type.contains("FAT12") { return .fat12 }
                return fatFromPartitionType(mediaContent) ?? .fat
            case "apfs": return .apfs
            case "hfs": return .hfsPlus
            default:
                // Third-party drivers report kinds like "ufsd_NTFS" or "tuxera_ntfs".
                if kind.contains("ntfs") { return .ntfs }
                if kind.contains("exfat") { return .exFAT }
                return .other(volumeKind!)
            }
        }

        guard let content = mediaContent else { return .unknown }
        switch content.uppercased() {
        case PartitionTypes.apfsContainer, "APPLE_APFS", PartitionTypes.apfsVolume,
             PartitionTypes.apfsISC, PartitionTypes.apfsRecovery:
            return .apfs
        case PartitionTypes.hfsPlus, "APPLE_HFS", "APPLE_HFSX":
            return .hfsPlus
        default:
            return fatFromPartitionType(content) ?? .unknown
        }
    }

    private static func fatFromPartitionType(_ content: String?) -> FilesystemType? {
        switch content {
        case "DOS_FAT_32", "Windows_FAT_32": .fat32
        case "DOS_FAT_16", "DOS_FAT_16_S", "Windows_FAT_16": .fat16
        case "DOS_FAT_12": .fat12
        default: nil
        }
    }
}

/// Partition type identifiers as reported in `DAMediaContent`.
enum PartitionTypes {
    static let efi = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    static let microsoftBasicData = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    static let microsoftReserved = "E3C9E316-0B5C-4DB8-817D-F92DF00215AE"
    static let windowsRecovery = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"
    static let linuxFilesystem = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
    static let linuxSwap = "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"
    static let hfsPlus = "48465300-0000-11AA-AA11-00306543ECAC"
    static let appleBoot = "426F6F74-0000-11AA-AA11-00306543ECAC"
    /// Partition holding an APFS container (the container's physical store).
    static let apfsContainer = "7C3457EF-0000-11AA-AA11-00306543ECAC"
    /// The synthesized container disk itself.
    static let apfsContainerScheme = "EF57347C-0000-11AA-AA11-00306543ECAC"
    static let apfsVolume = "41504653-0000-11AA-AA11-00306543ECAC"
    static let apfsISC = "69646961-6700-11AA-AA11-00306543ECAC"
    static let apfsRecovery = "52637672-7900-11AA-AA11-00306543ECAC"

    static func displayName(for content: String?) -> String? {
        guard let content, !content.isEmpty else { return nil }
        switch content.uppercased() {
        case efi: return "EFI System"
        case microsoftBasicData: return "Microsoft Basic Data"
        case microsoftReserved: return "Microsoft Reserved"
        case windowsRecovery: return "Windows Recovery"
        case linuxFilesystem: return "Linux Filesystem"
        case linuxSwap: return "Linux Swap"
        case hfsPlus, "APPLE_HFS", "APPLE_HFSX": return "Apple HFS+"
        case appleBoot, "APPLE_BOOT": return "Apple Boot"
        case apfsContainer, "APPLE_APFS": return "APFS Container"
        case apfsVolume: return "APFS Volume"
        case apfsISC: return "APFS (iSC)"
        case apfsRecovery: return "APFS Recovery"
        default:
            // MBR/APM types arrive as names like "DOS_FAT_32" or "Windows_NTFS".
            return content.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Partitions that hold boot/firmware data rather than user files.
    static func isSystem(_ content: String?) -> Bool {
        switch content?.uppercased() {
        case efi, microsoftReserved, windowsRecovery, appleBoot, "APPLE_BOOT", apfsISC, apfsRecovery, "EFI":
            true
        default:
            false
        }
    }

    static func isAPFSContainer(_ content: String?) -> Bool {
        switch content?.uppercased() {
        case apfsContainer, "APPLE_APFS", apfsISC, apfsRecovery: true
        default: false
        }
    }
}
