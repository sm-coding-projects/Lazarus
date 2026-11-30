import Foundation

/// Turns a flat set of disk nodes into a tree of drives → partitions → volumes.
/// Pure and deterministic, so it can be unit-tested with fixtures.
enum DriveCatalogBuilder {
    static func build(from infos: [RawDiskInfo], bootVolumeBSDName: String?) -> DriveCatalog {
        let byName = Dictionary(infos.map { ($0.bsdName, $0) }, uniquingKeysWith: { _, new in new })

        var children: [String: [RawDiskInfo]] = [:]
        for info in infos {
            if let parent = info.parentBSDName { children[parent, default: []].append(info) }
        }
        for key in children.keys {
            children[key]!.sort { naturalLess($0.bsdName, $1.bsdName) }
        }

        let bootRoot = bootVolumeBSDName.flatMap { physicalRoot(of: $0, in: byName) }

        let drives = infos
            .filter { $0.isWhole && $0.parentBSDName == nil && !$0.isNetworkVolume }
            .map { makeDrive(root: $0, children: children, isBoot: $0.bsdName == bootRoot) }
            .sorted { a, b in
                a.category != b.category ? a.category < b.category : naturalLess(a.bsdName, b.bsdName)
            }
        return DriveCatalog(drives: drives)
    }

    /// Walks up the media tree to the physical whole disk.
    static func physicalRoot(of bsdName: String, in byName: [String: RawDiskInfo]) -> String? {
        // If the exact node is missing (e.g. a snapshot not reported yet), fall back to its whole
        // disk: "disk3s1s1" → "disk3".
        let candidates = [bsdName, wholeDiskName(bsdName)].compactMap { $0 }
        guard var current = candidates.first(where: { byName[$0] != nil }) else { return nil }
        var visited: Set<String> = [current]
        while let parent = byName[current]?.parentBSDName, byName[parent] != nil {
            guard visited.insert(parent).inserted else { return nil }  // malformed cycle
            current = parent
        }
        return current
    }

    static func wholeDiskName(_ bsdName: String) -> String? {
        guard bsdName.hasPrefix("disk") else { return nil }
        let digits = bsdName.dropFirst(4).prefix(while: \.isNumber)
        return digits.isEmpty ? nil : "disk\(digits)"
    }

    /// "disk4s2" < "disk4s10"
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.numeric]) == .orderedAscending
    }

    private static func makeDrive(root: RawDiskInfo, children: [String: [RawDiskInfo]], isBoot: Bool) -> Drive {
        let isInternal = root.deviceInternal ?? false
        let connection = ConnectionType.detect(
            protocol: root.deviceProtocol, model: root.deviceModel, isInternal: isInternal
        )

        var medium = root.registry.medium
        if medium == .unknown, connection == .sdCard { medium = .flash }

        var volumes = volumes(under: root.bsdName, children: children, depth: 0)
        let hasWholeDiskVolume = root.volumeKind != nil
        if hasWholeDiskVolume {
            volumes.insert(makeVolume(root, role: .wholeDisk, children: nil), at: 0)
        }

        return Drive(
            bsdName: root.bsdName,
            displayName: displayName(root: root, connection: connection, volumes: volumes),
            vendor: root.deviceVendor,
            model: root.deviceModel,
            capacity: root.size,
            blockSize: root.blockSize,
            connection: connection,
            medium: medium,
            trim: root.registry.trim,
            isInternal: isInternal,
            isRemovable: root.isRemovable,
            isEjectable: root.isEjectable,
            isWritable: root.isWritable,
            isBootDisk: isBoot,
            partitionScheme: PartitionScheme.detect(content: root.mediaContent, hasWholeDiskVolume: hasWholeDiskVolume),
            volumes: volumes
        )
    }

    private static func volumes(under parent: String, children: [String: [RawDiskInfo]], depth: Int) -> [DriveVolume] {
        guard depth < 8 else { return [] }
        return (children[parent] ?? []).flatMap { child -> [DriveVolume] in
            // A whole disk below a partition is a synthesized APFS container: show its volumes
            // directly under the physical-store partition, the way users think about it.
            if child.isWhole {
                return volumes(under: child.bsdName, children: children, depth: depth + 1)
            }
            let role = role(of: child)
            // APFS volumes' children are snapshots, which aren't separate scan targets.
            let nested = role == .apfsVolume ? [] : volumes(under: child.bsdName, children: children, depth: depth + 1)
            return [makeVolume(child, role: role, children: nested.isEmpty ? nil : nested)]
        }
    }

    private static func role(of info: RawDiskInfo) -> DriveVolume.Role {
        if info.mediaContent?.uppercased() == PartitionTypes.apfsVolume { return .apfsVolume }
        if PartitionTypes.isAPFSContainer(info.mediaContent) { return .apfsContainer }
        return .partition
    }

    private static func makeVolume(_ info: RawDiskInfo, role: DriveVolume.Role, children: [DriveVolume]?) -> DriveVolume {
        let name: String? = switch role {
        case .apfsContainer: nil  // GPT labels like "Container" or "disk image" aren't helpful
        case .wholeDisk: info.volumeName
        case .partition, .apfsVolume: info.volumeName ?? info.mediaName
        }
        return DriveVolume(
            bsdName: info.bsdName,
            role: role,
            name: name,
            filesystem: FilesystemType.detect(
                volumeKind: info.volumeKind, volumeType: info.volumeType, mediaContent: info.mediaContent
            ),
            filesystemDescription: info.volumeType,
            partitionType: role == .wholeDisk ? nil : PartitionTypes.displayName(for: info.mediaContent),
            isSystemPartition: PartitionTypes.isSystem(info.mediaContent),
            size: info.size,
            mountPoint: info.volumePath,
            isEncrypted: info.isEncrypted,
            children: children
        )
    }

    private static func displayName(root: RawDiskInfo, connection: ConnectionType, volumes: [DriveVolume]) -> String {
        if connection == .diskImage {
            let firstNamed = volumes.flatMap { [$0] + ($0.children ?? []) }
                .first { !$0.isSystemPartition && $0.role != .apfsContainer && $0.name != nil }
            return firstNamed?.name ?? "Disk Image"
        }

        let vendor = root.deviceVendor ?? ""
        let model = root.deviceModel ?? ""
        let combined: String
        if model.isEmpty {
            combined = vendor
        } else if vendor.isEmpty || model.lowercased().hasPrefix(vendor.lowercased()) {
            combined = model  // avoid "Samsung Samsung PSSD T7"
        } else {
            combined = "\(vendor) \(model)"
        }
        if !combined.isEmpty { return combined }

        if let media = root.mediaName {
            let stripped = media.hasSuffix(" Media") ? String(media.dropLast(" Media".count)) : media
            if !stripped.isEmpty { return stripped }
        }
        return "Untitled Drive"
    }
}
