import Foundation

/// When a hostd that ended restarts at the first delay (moved out of MobileHostSupervisor.swift).
extension MobileHostSupervisor {
    /// A run up this long (seconds) resets the backoff.
    static let healthyRun: TimeInterval = 60
    /// A run online this long (seconds) resets the backoff: it reached the
    /// service and served, so its end is not a crash loop.
    static let healthyOnline: TimeInterval = 5

    /// Whether a run that started at `started`, came online at `online` (nil:
    /// never) and ended at `ended` starts the next restart from the first delay.
    /// Only a minute-long run counted before, so a hostd killed every 13-45 s
    /// (a crash, a kill, an update) came back after 7, 16, 32 and 61 s, and
    /// phones waited that long for the Mac (termqa round 4).
    static func resetsBackoff(started: Date, online: Date?, ended: Date) -> Bool {
        if ended.timeIntervalSince(started) >= healthyRun { return true }
        guard let online else { return false }
        return ended.timeIntervalSince(online) >= healthyOnline
    }
}
