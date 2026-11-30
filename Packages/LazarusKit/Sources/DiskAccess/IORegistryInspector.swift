import DiskArbitration
import Foundation
import IOKit

/// Reads the facts DiskArbitration leaves out: the media tree, SSD/HDD, and TRIM support.
public enum IORegistryInspector {
    static func inspect(_ disk: DADisk) -> RegistryInfo {
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL else { return .unknown }
        defer { IOObjectRelease(media) }

        if let parent = nearestMediaAncestorBSDName(of: media) {
            // Medium/TRIM only matter for the physical root, which is inspected separately.
            return RegistryInfo(parentBSDName: parent)
        }
        return RegistryInfo(parentBSDName: nil, medium: mediumType(of: media), trim: trimStatus(of: media))
    }

    private static func nearestMediaAncestorBSDName(of entry: io_registry_entry_t) -> String? {
        var current = entry
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<64 {
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else {
                return nil
            }
            IOObjectRelease(current)
            current = parent
            if IOObjectConformsTo(current, "IOMedia") != 0 {
                return property(current, "BSD Name") as? String
            }
        }
        return nil
    }

    /// `Device Characteristics → Medium Type` is published by the block storage device
    /// (NVMe, AHCI, and most USB/Thunderbolt bridges).
    private static func mediumType(of media: io_registry_entry_t) -> MediumType {
        guard let chars = searchUpward(media, "Device Characteristics") as? [String: Any],
              let type = chars["Medium Type"] as? String
        else { return .unknown }
        switch type {
        case "Solid State": return .ssd
        case "Rotational": return .hdd
        default: return .unknown
        }
    }

    /// `IOStorageFeatures → Unmap` on the block storage driver means the OS can issue TRIM/UNMAP.
    private static func trimStatus(of media: io_registry_entry_t) -> TrimStatus {
        if let features = searchUpward(media, "IOStorageFeatures") as? [String: Any],
           let unmap = features["Unmap"] as? Bool {
            return unmap ? .enabled : .disabled
        }
        // Older AHCI drivers publish a separate boolean.
        if let trim = searchUpward(media, "TRIM Support") as? Bool {
            return trim ? .enabled : .disabled
        }
        return .unknown
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func searchUpward(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(
            entry, kIOServicePlane, key as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        )
    }
}

public enum BootVolume {
    /// BSD name of the device mounted at `/`, e.g. `disk3s1s1` on a sealed system volume.
    public static func bsdName() -> String? {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { return nil }
        let from = withUnsafeBytes(of: &fs.f_mntfromname) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        guard from.hasPrefix("/dev/") else { return nil }
        return String(from.dropFirst("/dev/".count))
    }
}
