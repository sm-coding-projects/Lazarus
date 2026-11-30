import Foundation

/// Thread-safe "first caller wins" flag, e.g. to resume a continuation exactly once when both an
/// XPC reply and an XPC error handler might fire.
public final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    public init() {}

    /// Returns `true` for the first caller only.
    public func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
