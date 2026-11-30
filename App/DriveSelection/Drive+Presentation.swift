import DiskAccess
import Foundation

extension UInt64 {
    /// Decimal units (as Finder shows them): "64 GB".
    var byteString: String {
        Int64(clamping: self).formatted(.byteCount(style: .file))
    }
}

extension DriveCategory {
    var title: String {
        switch self {
        case .external: "External"
        case .internal: "Internal"
        case .diskImage: "Disk Images"
        }
    }
}

extension TrimStatus {
    var displayName: String {
        switch self {
        case .enabled: "Enabled"
        case .disabled: "Disabled"
        case .unknown: "Not reported"
        }
    }
}

extension Drive {
    var symbolName: String {
        switch connection {
        case .sdCard: "sdcard.fill"
        case .diskImage: "opticaldisc.fill"
        case .internal: "internaldrive.fill"
        default: isInternal ? "internaldrive.fill" : "externaldrive.fill"
        }
    }

    /// Sidebar subtitle: "1 TB · USB · exFAT"
    var summaryLine: String {
        var parts = [capacity.byteString, connection.displayName]
        let formats = filesystemSummary
        if !formats.isEmpty { parts.append(formats.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    /// Detail header subtitle: "1 TB USB SSD · /dev/disk6"
    var headerLine: String {
        var kind = [capacity.byteString, connection.displayName]
        if medium != .unknown { kind.append(medium.displayName) }
        return kind.joined(separator: " ") + " · " + devicePath
    }
}

extension DriveVolume {
    var symbolName: String {
        if isSystemPartition { return "gearshape" }
        switch role {
        case .apfsContainer: return "shippingbox"
        case .wholeDisk, .partition, .apfsVolume: return mountPoint == nil ? "internaldrive" : "internaldrive.fill"
        }
    }

    var formatDescription: String {
        if filesystem != .unknown {
            return isEncrypted ? "\(filesystem.displayName) (Encrypted)" : filesystem.displayName
        }
        return partitionType ?? "Unknown"
    }
}
