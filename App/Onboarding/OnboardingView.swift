import AppKit
import SwiftUI

/// First-run setup: install the disk access helper (required) and, optionally, grant Full Disk Access.
struct OnboardingView: View {
    @Environment(HelperManager.self) private var helper
    @Environment(\.dismiss) private var dismiss
    @State private var hasFullDiskAccess = FullDiskAccess.isGranted

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set Up Lazarus")
                        .font(.title.weight(.semibold))
                    Text("Lazarus needs permission to read drives directly. It only ever reads from them.")
                        .foregroundStyle(.secondary)
                }
            }

            StepCard(
                number: 1,
                title: "Install the disk access helper",
                badge: "Required",
                isDone: helper.isReady,
                explanation: "Reading a drive sector by sector needs administrator rights. Lazarus installs a small background helper that opens drives read-only and passes them to the app. It never writes to a drive and can't open your startup disk."
            ) {
                helperControls
            }

            StepCard(
                number: 2,
                title: "Allow Full Disk Access",
                badge: "Recommended",
                isDone: hasFullDiskAccess,
                explanation: "Lets Lazarus read disk images and save recovered files to any folder without macOS blocking it partway through. In Privacy & Security › Full Disk Access, turn on Lazarus. If it isn't listed, click + and choose it from Applications. You may need to reopen Lazarus afterwards."
            ) {
                if !hasFullDiskAccess {
                    Button("Open Privacy Settings") { FullDiskAccess.openSettings() }
                }
            }

            HStack {
                Spacer()
                if !helper.isReady {
                    Button("Later") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Button("Continue") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!helper.isReady)
            }
        }
        .padding(24)
        .frame(width: 560)
        // Approval and FDA happen in System Settings, so re-check whenever we come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasFullDiskAccess = FullDiskAccess.isGranted
            Task { await helper.refresh() }
        }
        .task {
            // Poll while waiting for approval, in case System Settings is open beside us.
            while !Task.isCancelled {
                hasFullDiskAccess = FullDiskAccess.isGranted
                if helper.state == .requiresApproval { await helper.refresh() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder
    private var helperControls: some View {
        switch helper.state {
        case .checking:
            ProgressView().controlSize(.small)
        case .notInstalled:
            Button("Install Helper…") { Task { await helper.install() } }
                .disabled(helper.isWorking)
        case .requiresApproval:
            VStack(alignment: .leading, spacing: 6) {
                Text("Turn on **Lazarus** under *Allow in the Background* in System Settings › General › Login Items & Extensions.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Login Items Settings") { helper.openLoginItemsSettings() }
            }
        case .ready:
            EmptyView()
        case .unreachable(let message), .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try Again") { Task { await helper.install() } }
                    Button("Open Login Items Settings") { helper.openLoginItemsSettings() }
                }
                .disabled(helper.isWorking)
            }
        }
    }
}

private struct StepCard<Controls: View>: View {
    let number: Int
    let title: String
    let badge: String
    let isDone: Bool
    let explanation: String
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(isDone ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                if isDone {
                    Image(systemName: "checkmark").font(.caption.bold())
                } else {
                    Text("\(number)").font(.callout.bold())
                }
            }
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(title).font(.headline)
                    Text(isDone ? "Done" : badge)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Text(explanation)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                controls
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(number): \(title), \(isDone ? "done" : badge)")
    }
}
