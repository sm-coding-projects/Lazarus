import Foundation

/// A point-in-time view of a running scan, for the UI.
public struct ScanProgress: Equatable, Sendable {
    public var phase: String
    public var bytesProcessed: UInt64
    public var totalBytes: UInt64
    public var itemsFound: Int
    public var unreadableBytes: UInt64
    /// Time spent scanning, excluding pauses.
    public var activeTime: TimeInterval
    public var bytesPerSecond: Double?
    /// `nil` until there's enough data for a stable estimate.
    public var estimatedRemaining: TimeInterval?
    public var isPaused: Bool

    public init(phase: String, bytesProcessed: UInt64, totalBytes: UInt64, itemsFound: Int,
                unreadableBytes: UInt64 = 0, activeTime: TimeInterval = 0, bytesPerSecond: Double? = nil,
                estimatedRemaining: TimeInterval? = nil, isPaused: Bool = false) {
        self.phase = phase; self.bytesProcessed = bytesProcessed; self.totalBytes = totalBytes
        self.itemsFound = itemsFound; self.unreadableBytes = unreadableBytes; self.activeTime = activeTime
        self.bytesPerSecond = bytesPerSecond; self.estimatedRemaining = estimatedRemaining; self.isPaused = isPaused
    }

    public var fraction: Double {
        totalBytes == 0 ? 0 : min(1, Double(bytesProcessed) / Double(totalBytes))
    }
}

/// Smoothed throughput and ETA.
///
/// Drive speed swings a lot (cache bursts, slow regions, bad sectors), so an instantaneous
/// rate makes the ETA jump around. This keeps an exponentially weighted average of the rate
/// over sample windows of about a second, and gives no ETA until it has `warmUp` seconds of
/// data.
public struct ThroughputEstimator: Sendable {
    public var smoothing: Double
    public var warmUp: TimeInterval
    public var window: TimeInterval

    private var rate: Double?
    private var windowStartTime: TimeInterval?
    private var windowStartBytes: UInt64 = 0
    private var firstSampleTime: TimeInterval?

    public init(smoothing: Double = 0.3, warmUp: TimeInterval = 2, window: TimeInterval = 1) {
        self.smoothing = smoothing
        self.warmUp = warmUp
        self.window = window
    }

    /// Feed the cumulative byte count at an active-time instant (pauses excluded).
    public mutating func record(bytes: UInt64, at time: TimeInterval) {
        guard let start = windowStartTime else {
            windowStartTime = time
            windowStartBytes = bytes
            firstSampleTime = time
            return
        }
        let dt = time - start
        guard dt >= window else { return }
        let instant = Double(bytes &- windowStartBytes) / dt
        rate = rate.map { smoothing * instant + (1 - smoothing) * $0 } ?? instant
        windowStartTime = time
        windowStartBytes = bytes
    }

    public var bytesPerSecond: Double? { rate }

    public func estimatedRemaining(bytesLeft: UInt64, at time: TimeInterval) -> TimeInterval? {
        guard let rate, rate > 0, let first = firstSampleTime, time - first >= warmUp else { return nil }
        return Double(bytesLeft) / rate
    }
}

/// Measures active time: a stopwatch that stops while the scan is paused.
struct ActiveClock: Sendable {
    private var accumulated: TimeInterval = 0
    private var runningSince: ContinuousClock.Instant?

    init(running: Bool = true) {
        if running { runningSince = .now }
    }

    var isRunning: Bool { runningSince != nil }

    var elapsed: TimeInterval {
        accumulated + (runningSince.map { Self.seconds(ContinuousClock.now - $0) } ?? 0)
    }

    mutating func stop() {
        if let since = runningSince {
            accumulated += Self.seconds(ContinuousClock.now - since)
            runningSince = nil
        }
    }

    mutating func start() {
        if runningSince == nil { runningSince = .now }
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
