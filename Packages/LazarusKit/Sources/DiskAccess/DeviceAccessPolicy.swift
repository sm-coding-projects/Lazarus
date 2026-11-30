import Foundation
import IOKit

/// Decides which devices the privileged helper may open. The helper runs as root and serves an
/// unprivileged client, so every request is checked again here no matter what the app already
/// checked.
public enum DeviceAccessPolicy {
    public enum Decision: Equatable, Sendable {
        case allowed(rawDevicePath: String)
        case invalidName
        case noSuchDevice
        case bootDisk
    }

    /// Checks a request from the app. `bootVolumeBSDName` is injectable for tests.
    public static func evaluate(
        bsdName: String,
        bootVolumeBSDName: String? = BootVolume.bsdName(),
        physicalRoot: (String) -> String? = IORegistryInspector.physicalRoot(ofBSDName:)
    ) -> Decision {
        guard isValidBSDName(bsdName) else { return .invalidName }
        guard let root = physicalRoot(bsdName) else { return .noSuchDevice }
        if let boot = bootVolumeBSDName, physicalRoot(boot) == root { return .bootDisk }
        return .allowed(rawDevicePath: "/dev/r\(bsdName)")
    }

    /// `disk4`, `disk4s2`, `disk5s1s1`: nothing that could resolve to another path.
    public static func isValidBSDName(_ name: String) -> Bool {
        guard name.count <= 32, name.hasPrefix("disk") else { return false }
        var rest = Substring(name.dropFirst(4))
        func takeNumber() -> Bool {
            let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
            guard !digits.isEmpty else { return false }
            rest = rest.dropFirst(digits.count)
            return true
        }
        guard takeNumber() else { return false }
        while !rest.isEmpty {
            guard rest.first == "s" else { return false }
            rest = rest.dropFirst()
            guard takeNumber() else { return false }
        }
        return true
    }
}

extension IORegistryInspector {
    /// BSD name of the topmost `IOMedia` above (or equal to) `bsdName`, i.e. the physical disk.
    /// `nil` if no such device exists. Synchronous, so the helper can use it per request.
    public static func physicalRoot(ofBSDName bsdName: String) -> String? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)  // consumes `matching`
        guard media != IO_OBJECT_NULL else { return nil }

        var root = bsdName
        var current = media  // owned
        defer { IOObjectRelease(current) }
        for _ in 0..<64 {
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(current)
            current = parent
            if IOObjectConformsTo(current, "IOMedia") != 0,
               let name = IORegistryEntryCreateCFProperty(current, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
                   .takeRetainedValue() as? String {
                root = name
            }
        }
        return root
    }
}
