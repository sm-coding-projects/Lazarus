import Foundation

/// The XPC interface exported by the privileged helper.
///
/// The helper's whole job is to open a disk device read-only (which needs root) and hand
/// the descriptor to the app. It never reads or parses the disk's contents itself.
@objc public protocol LazarusHelperProtocol {
    /// The helper's build number (`CFBundleVersion`), so the app can spot a stale daemon.
    func version(reply: @escaping @Sendable (String) -> Void)

    /// Exits the helper right after replying. launchd starts it again, from the binary currently in the
    /// app bundle, on the next connection. Used after an app update replaced the helper.
    func shutdown(reply: @escaping @Sendable () -> Void)

    /// Opens `/dev/r<bsdName>` with `O_RDONLY` and returns it. Errors use `HelperError.domain`.
    func openDevice(bsdName: String, reply: @escaping @Sendable (FileHandle?, NSError?) -> Void)
}

public enum HelperIdentity {
    /// The helper's launchd label, Mach service name and bundle identifier are all
    /// `<app bundle id>.helper`. Both sides derive it from their own bundle identifier, so there's no
    /// shared constant that could drift from the build settings.
    public static func helperIdentifier(forAppIdentifier app: String) -> String { app + ".helper" }

    public static func appIdentifier(forHelperIdentifier helper: String) -> String? {
        helper.hasSuffix(".helper") ? String(helper.dropLast(".helper".count)) : nil
    }

    public static func launchdPlistName(forAppIdentifier app: String) -> String {
        helperIdentifier(forAppIdentifier: app) + ".plist"
    }
}

public enum HelperError {
    public static let domain = "Lazarus.HelperError"

    public enum Code: Int, Sendable {
        /// The name isn't a disk node (`diskN` / `diskNsM`) or no such device exists.
        case invalidDevice = 1
        /// Refused: the device belongs to the disk the system booted from.
        case bootDiskRefused = 2
        /// `open(2)` failed. `NSUnderlyingErrorKey` holds the POSIX error.
        case openFailed = 3
    }

    public static func make(_ code: Code, _ message: String, errno err: Int32? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let err {
            info[NSUnderlyingErrorKey] = NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return NSError(domain: domain, code: code.rawValue, userInfo: info)
    }
}
