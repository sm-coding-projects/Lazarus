import DiskArbitration
import Foundation

/// IORegistry facts about one disk node, which DiskArbitration doesn't expose.
struct RegistryInfo: Hashable, Sendable {
    /// BSD name of the nearest `IOMedia` ancestor, or `nil` for a physical whole disk.
    /// For an APFS volume `disk5s1` → `disk5` (synthesized container) → `disk4s2` → `disk4`.
    var parentBSDName: String?
    var medium: MediumType = .unknown
    var trim: TrimStatus = .unknown

    static let unknown = RegistryInfo()
}

/// A flattened, `Sendable` snapshot of one BSD disk node (whole disk, partition, or volume).
struct RawDiskInfo: Hashable, Sendable {
    var bsdName: String
    var isWhole: Bool
    var isLeaf: Bool = false
    var size: UInt64 = 0
    var blockSize: UInt64 = 512
    var mediaName: String?
    var mediaContent: String?
    var isRemovable: Bool = false
    var isEjectable: Bool = false
    var isWritable: Bool = false
    var isEncrypted: Bool = false
    var volumeName: String?
    var volumeKind: String?
    var volumeType: String?
    var volumePath: URL?
    var isNetworkVolume: Bool = false
    /// `nil` when DiskArbitration omits the key (it does for disk images).
    var deviceInternal: Bool?
    var deviceProtocol: String?
    var deviceModel: String?
    var deviceVendor: String?
    var registry: RegistryInfo = .unknown

    var parentBSDName: String? { registry.parentBSDName }
}

extension RawDiskInfo {
    /// Parses a `DADiskCopyDescription` dictionary.
    init?(description d: [String: Any], registry: RegistryInfo) {
        func string(_ key: CFString) -> String? {
            guard let s = d[key as String] as? String else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func bool(_ key: CFString) -> Bool? { (d[key as String] as? NSNumber)?.boolValue }
        func uint(_ key: CFString) -> UInt64? { (d[key as String] as? NSNumber)?.uint64Value }

        guard let bsd = string(kDADiskDescriptionMediaBSDNameKey) else { return nil }
        self.init(bsdName: bsd, isWhole: bool(kDADiskDescriptionMediaWholeKey) ?? false)
        isLeaf = bool(kDADiskDescriptionMediaLeafKey) ?? false
        size = uint(kDADiskDescriptionMediaSizeKey) ?? 0
        blockSize = uint(kDADiskDescriptionMediaBlockSizeKey) ?? 512
        mediaName = string(kDADiskDescriptionMediaNameKey)
        mediaContent = string(kDADiskDescriptionMediaContentKey)
        isRemovable = bool(kDADiskDescriptionMediaRemovableKey) ?? false
        isEjectable = bool(kDADiskDescriptionMediaEjectableKey) ?? false
        isWritable = bool(kDADiskDescriptionMediaWritableKey) ?? false
        isEncrypted = bool(kDADiskDescriptionMediaEncryptedKey) ?? false
        volumeName = string(kDADiskDescriptionVolumeNameKey)
        volumeKind = string(kDADiskDescriptionVolumeKindKey)
        volumeType = string(kDADiskDescriptionVolumeTypeKey)
        volumePath = d[kDADiskDescriptionVolumePathKey as String] as? URL
        isNetworkVolume = bool(kDADiskDescriptionVolumeNetworkKey) ?? false
        deviceInternal = bool(kDADiskDescriptionDeviceInternalKey)
        deviceProtocol = string(kDADiskDescriptionDeviceProtocolKey)
        deviceModel = string(kDADiskDescriptionDeviceModelKey)
        deviceVendor = string(kDADiskDescriptionDeviceVendorKey)
        self.registry = registry
    }
}
