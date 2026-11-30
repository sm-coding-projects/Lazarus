import DiskAccess
import Foundation

/// Why a recovery destination can't be used.
public enum DestinationProblem: Error, Equatable, Sendable {
    /// The destination is on the drive being recovered from. Writing there could overwrite the very
    /// data being recovered.
    case sameDriveAsSource
    case notAFolder
    case notWritable
    case insufficientSpace(needed: UInt64, available: UInt64)

    public var message: String {
        switch self {
        case .sameDriveAsSource:
            "This folder is on the drive you're recovering from. Saving there could overwrite the files you're trying to recover. Choose a folder on a different drive."
        case .notAFolder:
            "Choose a folder to save the recovered files in."
        case .notWritable:
            "Lazarus can't write to this folder. Choose another folder, or check its permissions."
        case .insufficientSpace(let needed, let available):
            "There isn't enough free space: the files need \(Int64(clamping: needed).formatted(.byteCount(style: .file))), but only \(Int64(clamping: available).formatted(.byteCount(style: .file))) is available."
        }
    }
}

public enum DestinationValidator {
    /// Checks that `destination` is a writable folder with room for `requiredBytes`, and that it's
    /// not on the physical disk `sourcePhysicalRoot` (e.g. "disk4").
    ///
    /// The comparison is by *physical* disk, so it also catches a destination on an APFS volume inside
    /// a container that lives on the source drive, or on another partition of the same drive.
    public static func check(
        destination: URL,
        sourcePhysicalRoot: String?,
        requiredBytes: UInt64,
        physicalRoot: (URL) -> String? = physicalRoot(ofVolumeContaining:),
        freeSpace: (URL) -> UInt64? = availableCapacity(at:)
    ) -> DestinationProblem? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .notAFolder
        }
        if let source = sourcePhysicalRoot, let destRoot = physicalRoot(destination), destRoot == source {
            return .sameDriveAsSource
        }
        guard FileManager.default.isWritableFile(atPath: destination.path) else { return .notWritable }
        if let available = freeSpace(destination), available < requiredBytes {
            return .insufficientSpace(needed: requiredBytes, available: available)
        }
        return nil
    }

    /// BSD name of the physical disk holding the volume that contains `url`, or `nil` for network and
    /// other non-disk volumes.
    public static func physicalRoot(ofVolumeContaining url: URL) -> String? {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return nil }
        let from = withUnsafeBytes(of: &fs.f_mntfromname) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        guard from.hasPrefix("/dev/") else { return nil }
        return IORegistryInspector.physicalRoot(ofBSDName: String(from.dropFirst(5)))
    }

    public static func availableCapacity(at url: URL) -> UInt64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return UInt64(important) }
        return values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
    }
}
