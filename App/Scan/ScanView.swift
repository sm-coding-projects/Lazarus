import AppKit
import LazarusCore
import SwiftUI

/// Full-window scan screen: live progress while scanning, then a summary.
struct ScanView: View {
    @Environment(ScanCoordinator.self) private var scans
    @State private var confirmingCancel = false
    @State private var confirmingClose = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    content
                }
                .padding(32)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
        }
        .navigationTitle(scans.driveName)
        .navigationSubtitle(scans.targetDescription)
        .confirmationDialog("Stop scanning?", isPresented: $confirmingCancel) {
            Button("Stop Scan", role: .destructive) { scans.cancel() }
            Button("Keep Scanning", role: .cancel) {}
        } message: {
            Text("Files found so far are kept, and you can save them.")
        }
        .confirmationDialog("Save the scan results before closing?", isPresented: $confirmingClose) {
            Button("Save…") { Task { if await saveScan() { scans.close() } } }
            Button("Don't Save", role: .destructive) { scans.close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If you don't save them, you'll need to scan the drive again to see these results.")
        }
        .alert("Couldn't Save the Scan", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: headerSymbol)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(headerTint)
                .frame(width: 48)
                .symbolEffect(.pulse, isActive: scans.state == .scanning && !scans.isPaused)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.title2.weight(.semibold))
                Text("\(scans.mode == .deep ? "Deep scan" : "Quick scan") of \(scans.driveName): \(scans.targetDescription)")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var headerTitle: String {
        switch scans.state {
        case .idle: ""
        case .preparing: "Preparing…"
        case .scanning: scans.isPaused ? "Scan Paused" : "Scanning…"
        case .failed: "Scan Couldn't Start"
        case .finished(let summary):
            switch summary.record.status {
            case .completed: "Scan Complete"
            case .cancelled: "Scan Stopped"
            case .disconnected: "Drive Disconnected"
            case .failed: "Scan Failed"
            case .running: "Scan Interrupted"
            }
        }
    }

    private var headerSymbol: String {
        switch scans.state {
        case .finished(let s) where s.record.status == .completed: "checkmark.circle"
        case .finished(let s) where s.record.status == .disconnected: "externaldrive.badge.xmark"
        case .finished, .failed: "exclamationmark.circle"
        default: "magnifyingglass"
        }
    }

    private var headerTint: AnyShapeStyle {
        switch scans.state {
        case .finished(let s) where s.record.status == .completed: AnyShapeStyle(.green)
        case .finished, .failed: AnyShapeStyle(.orange)
        default: AnyShapeStyle(.tint)
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch scans.state {
        case .idle:
            EmptyView()
        case .preparing:
            ProgressView("Opening the drive read-only…")
                .controlSize(.small)
        case .scanning:
            if let p = scans.progress {
                LiveProgress(progress: p)
            } else {
                ProgressView().controlSize(.small)
            }
        case .failed(let message):
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .finished(let summary):
            SummaryView(summary: summary)
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        HStack {
            switch scans.state {
            case .preparing:
                Spacer()
                Button("Cancel") { scans.cancel() }
                    .keyboardShortcut(.cancelAction)
            case .scanning:
                Text("Lazarus only reads from the drive. Nothing on it is changed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if scans.isPaused {
                    Button("Resume") { scans.resume() }
                } else {
                    Button("Pause") { scans.pause() }
                }
                Button("Stop…") { confirmingCancel = true }
                    .keyboardShortcut(.cancelAction)
            case .finished:
                Spacer()
                Button("Save Scan…") { Task { await saveScan() } }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Done") { scans.hasUnsavedResults ? (confirmingClose = true) : scans.close() }
                    .keyboardShortcut(.defaultAction)
            case .failed, .idle:
                Spacer()
                Button("Done") { scans.close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// Returns `true` if the scan was saved.
    @discardableResult
    private func saveScan() async -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.lazarusScan]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(scans.driveName) \(Date().formatted(.iso8601.year().month().day())).\(ResultStore.fileExtension)"
        panel.message = "Save these results to reopen them later without scanning again. Don't save to the drive being scanned."
        guard await panel.begin() == .OK, let url = panel.url else { return false }
        do {
            try await scans.save(to: url)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

// MARK: - Live progress

private struct LiveProgress: View {
    let progress: ScanProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(progress.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 34, weight: .semibold).monospacedDigit())
                        .contentTransition(.numericText())
                    Spacer()
                    Text(progress.isPaused ? "Paused" : progress.phase)
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Scan progress")
                    .accessibilityValue(Text(progress.fraction, format: .percent.precision(.fractionLength(0))))
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                row("Scanned", "\(progress.bytesProcessed.byteString) of \(progress.totalBytes.byteString)")
                row("Files found", progress.itemsFound.formatted())
                row("Speed", progress.bytesPerSecond.map { "\(UInt64($0).byteString)/s" } ?? "Measuring…")
                row("Time remaining", timeRemaining)
                row("Elapsed", Duration.seconds(progress.activeTime).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                if progress.unreadableBytes > 0 {
                    GridRow {
                        Text("Unreadable").foregroundStyle(.secondary)
                        Label("\(progress.unreadableBytes.byteString) of bad sectors skipped", systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }
            .font(.callout.monospacedDigit())
        }
    }

    private var timeRemaining: String {
        if progress.isPaused { return "Paused" }
        guard let eta = progress.estimatedRemaining else { return "Estimating…" }
        if eta < 60 { return "Less than a minute" }
        return "About " + Duration.seconds(eta).formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 2))
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value)
        }
    }
}

// MARK: - Summary

private struct SummaryView: View {
    let summary: ScanSummary

    private var record: ScanRecord { summary.record }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let message = statusMessage {
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(summary.totalItems.formatted())
                    .font(.system(size: 34, weight: .semibold).monospacedDigit())
                Text(summary.totalItems == 1 ? "recoverable file found" : "recoverable files found")
                    .foregroundStyle(.secondary)
            }

            if summary.totalItems > 0 {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(FileCategory.allCases, id: \.self) { category in
                        if let n = summary.byCategory[category], n > 0 {
                            GridRow {
                                Label(category.title, systemImage: category.symbolName)
                                Text(n.formatted()).monospacedDigit()
                            }
                        }
                    }
                }
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("Scanned").foregroundStyle(.secondary)
                    Text("\(record.bytesScanned.byteString) of \(record.totalBytes.byteString)")
                }
                GridRow {
                    Text("Started").foregroundStyle(.secondary)
                    Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                }
                if let finished = record.finishedAt {
                    GridRow {
                        Text("Duration").foregroundStyle(.secondary)
                        Text(Duration.seconds(finished.timeIntervalSince(record.startedAt))
                            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                    }
                }
                if record.unreadableBytes > 0 {
                    GridRow {
                        Text("Unreadable").foregroundStyle(.secondary)
                        Label("\(record.unreadableBytes.byteString) of bad sectors. This drive may be failing; consider imaging it before scanning again.",
                              systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.callout.monospacedDigit())
        }
    }

    private var statusMessage: String? {
        switch record.status {
        case .completed: nil
        case .cancelled: "The scan was stopped before it finished. Files found until then are listed."
        case .disconnected: "The drive was disconnected, so the scan couldn't finish. Files found until then are kept. Reconnect the drive and scan again to search the rest."
        case .failed: record.errorMessage ?? "Something went wrong during the scan."
        case .running: "This scan didn't finish: Lazarus quit while it was running. Files found until then are listed."
        }
    }
}

extension FileCategory {
    var title: String {
        switch self {
        case .photo: "Photos"
        case .raw: "RAW photos"
        case .video: "Videos"
        case .document: "Documents"
        case .archive: "Archives"
        case .other: "Other"
        }
    }

    var symbolName: String {
        switch self {
        case .photo: "photo"
        case .raw: "camera.aperture"
        case .video: "film"
        case .document: "doc.text"
        case .archive: "archivebox"
        case .other: "doc"
        }
    }
}
