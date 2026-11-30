// LazarusHelper: the privileged launch daemon.
//
// launchd starts it on demand (registered by the app through SMAppService) and it runs as root.
// It does one thing: open a disk device read-only and pass the descriptor to the verified Lazarus
// app over XPC. It never reads or parses disk contents, so parser bugs can't run as root.

import DiskAccess
import Foundation
import LazarusCore
import os

let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "lazarus.helper", category: "helper")

guard let helperID = Bundle.main.bundleIdentifier,
      let appID = HelperIdentity.appIdentifier(forHelperIdentifier: helperID)
else {
    log.fault("Helper has no embedded Info.plist bundle identifier; refusing to start")
    exit(EXIT_FAILURE)
}

#if DEBUG
let allowAdHocClients = true
#else
let allowAdHocClients = false
#endif

// The client must be signed like this helper: same Team ID, identifier = app's bundle ID.
guard let clientRequirement = CodeSigning.peerRequirement(
    identifier: appID, teamID: CodeSigning.currentTeamID(), allowAdHoc: allowAdHocClients
) else {
    log.fault("Release helper is not Developer ID signed; refusing all connections")
    exit(EXIT_FAILURE)
}

final class HelperService: NSObject, LazarusHelperProtocol {
    func version(reply: @escaping @Sendable (String) -> Void) {
        reply(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0")
    }

    func shutdown(reply: @escaping @Sendable () -> Void) {
        log.notice("Shutdown requested by client")
        reply()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(EXIT_SUCCESS) }
    }

    func openDevice(bsdName: String, reply: @escaping @Sendable (FileHandle?, NSError?) -> Void) {
        switch DeviceAccessPolicy.evaluate(bsdName: bsdName) {
        case .invalidName:
            log.error("Rejected malformed device name")
            reply(nil, HelperError.make(.invalidDevice, "“\(bsdName)” isn't a disk device name."))
        case .noSuchDevice:
            reply(nil, HelperError.make(.invalidDevice, "The disk \(bsdName) is not connected."))
        case .bootDisk:
            log.notice("Refused access to boot disk node \(bsdName, privacy: .public)")
            reply(nil, HelperError.make(.bootDiskRefused, "Lazarus can't scan the disk your Mac started up from."))
        case .allowed(let path):
            // O_RDONLY: the descriptor can never be used to write to the source drive.
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                let err = errno
                log.error("open(\(path, privacy: .public)) failed: \(err)")
                reply(nil, HelperError.make(.openFailed, "Couldn't open \(path): \(String(cString: strerror(err)))", errno: err))
                return
            }
            log.info("Opened \(path, privacy: .public) read-only for client")
            // The FileHandle is sent over XPC (the descriptor is duplicated into the client),
            // then closed here when the handle is deallocated.
            reply(FileHandle(fileDescriptor: fd, closeOnDealloc: true), nil)
        }
    }
}

/// Exits after a period with no clients; launchd relaunches the helper on the next connection.
final class IdleTracker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "lazarus.helper.idle")
    private var active = 0
    private var timer: DispatchWorkItem?
    private let timeout: DispatchTimeInterval = .seconds(120)

    func connectionOpened() { queue.async { self.active += 1; self.timer?.cancel(); self.timer = nil } }
    func connectionClosed() { queue.async { self.active -= 1; self.armIfIdle() } }
    func start() { queue.async { self.armIfIdle() } }

    private func armIfIdle() {
        guard active <= 0 else { return }
        timer?.cancel()
        let work = DispatchWorkItem {
            log.info("Idle; exiting until launchd needs us again")
            exit(EXIT_SUCCESS)
        }
        timer = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let requirement: String
    let idle: IdleTracker

    init(requirement: String, idle: IdleTracker) {
        self.requirement = requirement
        self.idle = idle
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The kernel-verified signature of the peer is checked on every message; a peer that
        // doesn't match has its connection invalidated before any method runs.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: LazarusHelperProtocol.self)
        connection.exportedObject = HelperService()
        let idle = self.idle
        idle.connectionOpened()
        let once = OnceFlag()
        connection.invalidationHandler = {
            if once.claim() { idle.connectionClosed() }
        }
        connection.resume()
        return true
    }
}

let idle = IdleTracker()
let delegate = ListenerDelegate(requirement: clientRequirement, idle: idle)
let listener = NSXPCListener(machServiceName: helperID)
listener.delegate = delegate
listener.resume()
idle.start()
log.info("LazarusHelper listening on \(helperID, privacy: .public)")
dispatchMain()
