public import Foundation

public extension SurfaceLatencyReporter {
    /// A push the person opened: its delivery to this phone (`UNNotification.date`, which the
    /// system stamps) to now. Wall-clock on both ends, so a phone clock that moved in between
    /// shows as a negative or very long gap, and those are dropped: only 0 to ``pushOpenLimit`` count.
    /// It includes the time the person took to tap, so it is read as a distribution, not a service time.
    /// Kept in any app state (a tap on the lock screen starts in the background): the recorder tags it with the state now.
    func recordPushOpen(deliveredAt: Date, now: Date = Date()) {
        let seconds = now.timeIntervalSince(deliveredAt)
        guard seconds.isFinite, seconds >= 0, seconds <= Self.pushOpenLimit else { return }
        emitAcrossSuspension(surface: .pushOpen, op: "notification", nanos: UInt64(seconds * 1_000_000_000), outcome: .ok)
    }

    /// Longer than this between a push's delivery and its opening is not a latency (an hour).
    static var pushOpenLimit: TimeInterval { 3600 }
}
