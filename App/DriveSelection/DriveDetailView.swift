import DiskAccess
import SwiftUI

struct DriveDetailView: View {
    let drive: Drive
    @State private var selectedVolumeID: DriveVolume.ID?

    private var selectedVolume: DriveVolume? {
        selectedVolumeID.flatMap { id in drive.allVolumes.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                header
                if drive.trimRisk != .none {
                    TrimWarning(risk: drive.trimRisk)
                }
                DriveFacts(drive: drive)
            }
            .padding(20)

            VolumeTable(volumes: drive.volumes, selection: $selectedVolumeID)

            ScanBar(drive: drive, volume: selectedVolume)
        }
        .navigationTitle(drive.displayName)
        .navigationSubtitle(drive.devicePath)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: drive.symbolName)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tint)
                .frame(width: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(drive.displayName)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                Text(drive.headerLine)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - TRIM warning

private struct TrimWarning: View {
    let risk: TrimRisk

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.yellow.opacity(0.35)))
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        risk == .likely ? "This SSD has TRIM enabled" : "This drive may use TRIM"
    }

    private var message: String {
        switch risk {
        case .likely:
            "With TRIM, an SSD usually erases deleted blocks in the background, so deleted files "
                + "are often unrecoverable. Chances get lower the longer the drive stays powered. "
                + "Avoid writing to it and scan as soon as possible."
        default:
            "This looks like flash storage, but macOS doesn't report whether TRIM is active. If it "
                + "is, deleted data may already be erased. Avoid writing to the drive."
        }
    }
}

// MARK: - Facts

private struct DriveFacts: View {
    let drive: Drive

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                fact("Connection", drive.connection.displayName)
                fact("Capacity", drive.capacity.byteString)
            }
            GridRow {
                fact("Media", drive.medium.displayName)
                fact("Partition Map", drive.partitionScheme.displayName)
            }
            GridRow {
                fact("TRIM", drive.trim.displayName)
                fact("Block Size", "\(drive.blockSize) bytes")
            }
            GridRow {
                fact("Model", drive.model ?? "—")
                fact("Access", "Read-only. Lazarus never writes to this drive")
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private func fact(_ label: String, _ value: String) -> some View {
        Text(label)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
        Text(value)
            .textSelection(.enabled)
            .padding(.trailing, 24)
    }
}

// MARK: - Volumes

private struct VolumeTable: View {
    let volumes: [DriveVolume]
    @Binding var selection: DriveVolume.ID?

    var body: some View {
        Table(volumes, children: \.children, selection: $selection) {
            TableColumn("Name") { volume in
                Label {
                    Text(volume.displayName)
                        .foregroundStyle(volume.isSystemPartition ? HierarchicalShapeStyle.secondary : .primary)
                } icon: {
                    Image(systemName: volume.symbolName)
                }
            }
            .width(min: 140, ideal: 200)

            TableColumn("Device") { volume in
                Text(volume.bsdName)
                    .monospaced()
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 80)

            TableColumn("Format") { volume in
                Text(volume.formatDescription)
            }
            .width(min: 80, ideal: 130)

            TableColumn("Size") { volume in
                Text(volume.size.byteString)
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 80)

            TableColumn("Mounted At") { volume in
                Text(volume.mountPoint?.path(percentEncoded: false) ?? "—")
                    .foregroundStyle(volume.mountPoint == nil ? .secondary : .primary)
                    .truncationMode(.middle)
            }
            .width(min: 90, ideal: 140)

            TableColumn("Quick Scan") { volume in
                Image(systemName: volume.supportsQuickScan ? "checkmark" : "minus")
                    .foregroundStyle(volume.supportsQuickScan ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                    .accessibilityLabel(volume.supportsQuickScan ? "Supported" : "Not supported")
            }
            .width(70)
        }
        .overlay {
            if volumes.isEmpty {
                Text("No partitions or volumes found. A deep scan can still search the raw drive.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
    }
}

// MARK: - Scan bar

private struct ScanBar: View {
    let drive: Drive
    let volume: DriveVolume?
    @Environment(HelperManager.self) private var helper
    @Environment(ScanCoordinator.self) private var scans

    private var quickScanSupported: Bool {
        if let volume { return volume.supportsQuickScan }
        return drive.allVolumes.contains(where: \.supportsQuickScan)
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Scan target")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(targetDescription)
                    .lineLimit(1)
            }
            Spacer()
            #if DEBUG
            TestReadButton(bsdName: volume?.bsdName ?? drive.bsdName)
            #endif
            Button("Quick Scan…") { scans.start(drive: drive, volume: volume, mode: .quick) }
                .disabled(!helper.isReady || !quickScanSupported || !ScanPlan.isAvailable(.quick))
                .help(quickScanHelp)
            Button("Deep Scan…") { scans.start(drive: drive, volume: volume, mode: .deep) }
                .buttonStyle(.borderedProminent)
                .disabled(!helper.isReady || !ScanPlan.isAvailable(.deep))
                .help(deepScanHelp)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var quickScanHelp: String {
        if !helper.isReady { return "Set up disk access first (Lazarus › Disk Access Setup…)" }
        if !quickScanSupported { return "No supported filesystem on this target. Use Deep Scan instead." }
        if !ScanPlan.isAvailable(.quick) { return "Quick scan isn't available yet" }
        return "Reads filesystem metadata to find recently deleted files with their original names"
    }

    private var deepScanHelp: String {
        if !helper.isReady { return "Set up disk access first (Lazarus › Disk Access Setup…)" }
        if !ScanPlan.isAvailable(.deep) { return "Deep scan isn't available yet" }
        #if DEBUG
        return "Debug: reads the whole drive through the scan engine (file carvers arrive in milestone 5)"
        #else
        return "Searches the whole drive for file signatures, even where filesystem metadata is gone"
        #endif
    }

    private var targetDescription: String {
        if let volume {
            "\(volume.displayName) (\(volume.bsdName)), \(volume.size.byteString)"
        } else {
            "Entire drive (\(drive.bsdName)), \(drive.capacity.byteString)"
        }
    }
}

#if DEBUG
/// Debug builds only: checks the path end to end (helper → descriptor → BlockDevice).
private struct TestReadButton: View {
    let bsdName: String
    @Environment(HelperManager.self) private var helper
    @State private var result: String?
    @State private var isReading = false

    var body: some View {
        Button("Test Read") {
            isReading = true
            Task {
                result = await Self.probe(bsdName)
                isReading = false
            }
        }
        .disabled(!helper.isReady || isReading)
        .help("Debug: open this device through the helper and read its first sector")
        .alert("Test Read: \(bsdName)", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
            Button("OK") {}
        } message: {
            Text(result ?? "")
        }
    }

    private static func probe(_ bsdName: String) async -> String {
        do {
            let device = try await HelperClient.shared.openDevice(bsdName: bsdName)
            let bytes = try await Task.detached { try device.read(at: 0, count: 64) }.value
            let hex = bytes.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
            return "Size: \(device.size.byteString) (\(device.size) bytes)\nSector: \(device.blockSize) bytes\nFirst bytes: \(hex)"
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }
}
#endif
