import Foundation

/// Lets a scan be paused between units of work.
///
/// Scanners call `waitWhilePaused()` at checkpoints. It returns immediately when running, and
/// suspends (using no thread) while paused. Cancelling the waiting task wakes it, so a paused
/// scan can still be cancelled.
public actor PauseGate {
    private var paused = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var onChange: (@Sendable (Bool) -> Void)?

    public init() {}

    public var isPaused: Bool { paused }

    /// Called with the new state whenever it changes (used to stop the active-time clock).
    public func setObserver(_ observer: @escaping @Sendable (Bool) -> Void) {
        onChange = observer
    }

    public func pause() {
        guard !paused else { return }
        paused = true
        onChange?(true)
    }

    public func resume() {
        guard paused else { return }
        paused = false
        onChange?(false)
        let toWake = waiters
        waiters.removeAll()
        for (_, c) in toWake { c.resume() }
    }

    public func waitWhilePaused() async {
        guard paused, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if !paused || Task.isCancelled {
                    c.resume()
                } else {
                    waiters[id] = c
                }
            }
        } onCancel: {
            Task { await self.wake(id) }
        }
    }

    private func wake(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}
