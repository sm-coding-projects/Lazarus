import AppKit
import LazarusCore
import Observation
import ServiceManagement

/// Installs and monitors the privileged helper through `SMAppService`.
@MainActor
@Observable
final class HelperManager {
    enum State: Equatable {
        case checking
        case notInstalled
        /// Registered, but the user still has to switch it on in System Settings.
        case requiresApproval
        /// Enabled and answering over XPC.
        case ready
        /// Enabled, but the helper doesn't respond (or reports an older build).
        case unreachable(String)
        case failed(String)
    }

    private(set) var state: State = .checking
    private(set) var isWorking = false

    private let service: SMAppService
    private let client: HelperClient

    init(client: HelperClient = .shared) {
        self.client = client
        let appID = Bundle.main.bundleIdentifier ?? "lazarus"
        service = SMAppService.daemon(plistName: HelperIdentity.launchdPlistName(forAppIdentifier: appID))
    }

    var isReady: Bool { state == .ready }

    /// Re-reads the registration status and, if enabled, checks the helper responds.
    func refresh() async {
        switch service.status {
        case .notRegistered:
            state = .notInstalled
        case .requiresApproval:
            state = .requiresApproval
        case .notFound:
            state = .failed("The helper is missing from the app bundle. Reinstall Lazarus.")
        case .enabled:
            await verifyReachable()
        @unknown default:
            state = .failed("Unexpected helper status.")
        }
    }

    func install() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try service.register()
        } catch {
            // The first registration of a daemon "fails" with requiresApproval until the user
            // switches it on. That isn't an error, so trust the status rather than the throw.
            if service.status != .requiresApproval {
                state = .failed(error.localizedDescription)
                return
            }
        }
        await refresh()
        if state == .requiresApproval { openLoginItemsSettings() }
    }

    func uninstall() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await service.unregister()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        await refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func verifyReachable() async {
        let expected = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        do {
            let version = try await client.version()
            if version == expected {
                state = .ready
            } else {
                // launchd runs the helper from inside the app bundle, so after an update the
                // running daemon may be the old binary. Stop it; launchd relaunches the new one.
                try? await client.shutdown()
                try await Task.sleep(for: .milliseconds(500))
                let retried = try await client.version()
                state = retried == expected
                    ? .ready
                    : .unreachable("The helper is out of date (build \(retried), expected \(expected)).")
            }
        } catch {
            state = .unreachable(error.localizedDescription)
        }
    }
}

/// Full Disk Access can't be queried directly. The standard check is to try opening a file that
/// only FDA can read.
enum FullDiskAccess {
    static var isGranted: Bool {
        let probe = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/com.apple.TCC/TCC.db").path
        let fd = open(probe, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
