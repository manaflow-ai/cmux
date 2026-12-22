import Foundation

/// The drawables a layer handed out that the screen has not shown yet. With `limit` of them queued every drawable is
/// in use (one on screen, the rest waiting for it), and the layer's next drawable would block the main thread until the
/// screen lets one go: the frame waits a tick instead (`ListSurface.drawIfNeeded`), and the main thread takes its
/// events. A drawable whose present never comes (a dropped one with no callback) cannot close the gate for good: past
/// `patience` seconds since the last one was taken, the gate opens again.
///
/// The Mac sidebar's fling with the pointer over the list waited in `nextDrawable` for 344 of its main thread's 2,630
/// busy samples (n500 on cmux19), the scroll's events queued behind it.
public final class ListDrawableGate: @unchecked Sendable {
    private let lock = NSLock()
    private var queued = 0
    private var lastTaken = 0.0
    private var longestWait = 0.0
    private var slowWaits = 0
    public let limit: Int
    public let patience: Double

    public init(limit: Int = 2, patience: Double = 0.1) {
        self.limit = limit
        self.patience = patience
    }

    /// Whether a drawable can be taken at `now` (seconds, any monotonic clock) without waiting for the screen.
    public func isOpen(now: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if queued >= limit, now - lastTaken > patience { queued = 0 }
        return queued < limit
    }

    /// A drawable was taken at `now`.
    public func took(now: Double) {
        lock.lock()
        defer { lock.unlock() }
        queued += 1
        lastTaken = now
    }

    /// A drawable taken before reached the screen (or was dropped): from any thread.
    public func shown() {
        lock.lock()
        defer { lock.unlock() }
        queued = max(0, queued - 1)
    }

    /// The layer took `ms` to hand out a drawable (or to give up, after its one-second timeout): from any thread. While
    /// it waits nothing reaches the screen. A fold on cmux23 (r19) showed no new frame for 1.04 to 1.06 s, the layer's
    /// timeout, while today's views moved on every frame.
    public func waited(_ ms: Double) {
        lock.lock()
        defer { lock.unlock() }
        longestWait = max(longestWait, ms)
        if ms > 50 { slowWaits += 1 }
    }

    /// The longest wait for a drawable and the waits over 50 ms since the last call, which starts them again.
    public func takeWaits() -> (longestMs: Double, over50: Int) {
        lock.lock()
        defer { lock.unlock() }
        defer { (longestWait, slowWaits) = (0, 0) }
        return (longestWait, slowWaits)
    }

    /// Drawables taken and not shown yet.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return queued
    }
}
