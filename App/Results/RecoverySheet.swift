import AppKit
import RecoveryWriter
import SwiftUI

/// Progress while recovering, then a summary of what succeeded and failed.
struct RecoverySheet: View {
    @Bindable var model: ResultsModel
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.recovery {
            case .idle, .preparing:
                ProgressView("Preparing…")
                    .frame(maxWidth: .infinity, minHeight: 80)
                HStack { Spacer(); Button("Cancel") { model.cancelRecovery() } }
            case .running(let p):
                running(p)
            case .finished(let outcome, let destination):
                finished(outcome, destination: destination)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }

    // MARK: Running

    private func running(_ p: RecoveryProgress) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recovering Files…").font(.title3.weight(.semibold))
            ProgressView(value: p.fraction)
            HStack {
                Text("\(p.itemsDone.formatted()) of \(p.itemsTotal.formatted()) files · \(p.bytesDone.byteString) of \(p.bytesTotal.byteString)")
                    .monospacedDigit()
                Spacer()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Text(p.currentName ?? " ")
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
            HStack {
                Text("The source drive is only read, never written to.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Stop") { confirmingStop = true }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .confirmationDialog("Stop recovering?", isPresented: $confirmingStop) {
            Button("Stop", role: .destructive) { model.cancelRecovery() }
            Button("Continue", role: .cancel) {}
        } message: {
            Text("Files already recovered are kept.")
        }
    }

    // MARK: Finished

    private func finished(_ o: RecoveryOutcome, destination: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: o.failed.isEmpty && o.skipped == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(o.failed.isEmpty && o.skipped == 0 ? .green : .orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline(o)).font(.title3.weight(.semibold))
                    Text("\(o.bytesRecovered.byteString) saved to “\(destination.lastPathComponent)”")
                        .foregroundStyle(.secondary)
                }
            }

            if let reason = stopReason(o) {
                Text(reason)
                    .fixedSize(horizontal: false, vertical: true)
            }

            let damaged = o.recovered.filter { $0.unreadableBytes > 0 }
            if !damaged.isEmpty {
                Label("\(damaged.count) recovered \(damaged.count == 1 ? "file has" : "files have") unreadable parts, filled with blank data.",
                      systemImage: "exclamationmark.triangle")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !o.failed.isEmpty {
                DisclosureGroup("\(o.failed.count) \(o.failed.count == 1 ? "file" : "files") couldn't be recovered") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(o.failed.enumerated()), id: \.offset) { _, f in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(f.name).lineLimit(1).truncationMode(.middle)
                                    Text(f.reason).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }

            HStack {
                Spacer()
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(o.recovered.prefix(1).map(\.url).isEmpty ? [destination] : [o.recovered[0].url])
                }
                Button("Done") { model.dismissRecovery() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func headline(_ o: RecoveryOutcome) -> String {
        let n = o.recovered.count
        return n == 0 ? "No Files Recovered" : "Recovered \(n.formatted()) \(n == 1 ? "File" : "Files")"
    }

    private func stopReason(_ o: RecoveryOutcome) -> String? {
        if o.sourceDisconnected {
            return "The source drive was disconnected, so \(o.skipped.formatted()) remaining \(o.skipped == 1 ? "file wasn't" : "files weren't") recovered. Reconnect it and recover again."
        }
        if o.destinationFull {
            return "The destination ran out of space, so \(o.skipped.formatted()) remaining \(o.skipped == 1 ? "file wasn't" : "files weren't") recovered. Free up space or choose another drive."
        }
        if o.wasCancelled, o.skipped > 0 {
            return "Recovery was stopped, so \(o.skipped.formatted()) \(o.skipped == 1 ? "file wasn't" : "files weren't") recovered."
        }
        return nil
    }
}
