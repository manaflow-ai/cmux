#if os(macOS)
import CmuxNextCompat
import Foundation
import Testing

/// `ScreenLockWatch`: Update When Idle asks the screen lock once a second while an update waits, so an ask never
/// reads the window server on the caller's thread (Sentry NEXT Nightly 2026-12-03: `SLSessionCopyCurrentDictionary <
/// UpdateIdleGate.screenLocked` stalled main 340-670 ms). An ask answers the last read and starts the next one off the
/// caller, one at a time.
struct ScreenLockWatchTests {
    /// The read jobs the watch scheduled, run when the test says, and the value the next read finds.
    nonisolated final class Jobs: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [@Sendable () -> Void] = []
        private var reads = 0
        private var value: Bool?

        var readCount: Int { lock.withLock { reads } }
        var scheduled: Int { lock.withLock { pending.count } }
        func set(_ value: Bool?) { lock.withLock { self.value = value } }
        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { pending.append(job) } }
        func read() -> Bool? { lock.withLock { reads += 1; return value } }
        func runAll() {
            let jobs = lock.withLock { () -> [@Sendable () -> Void] in defer { pending = [] }; return pending }
            jobs.forEach { $0() }
        }
    }

    private static func watch(_ jobs: Jobs) -> ScreenLockWatch {
        ScreenLockWatch(read: { jobs.read() }, schedule: { jobs.add($0) })
    }

    @Test func anAskNeverReadsTheSessionOnTheCaller() {
        let jobs = Jobs()
        jobs.set(true)
        let watch = Self.watch(jobs)
        #expect(watch.locked == nil, "before the first read lands the lock is unknown")
        #expect(jobs.readCount == 0, "the ask read the session on the caller")
        jobs.runAll()
        #expect(jobs.readCount == 1)
        #expect(watch.locked == true)
    }

    @Test func asksWhileAReadRunsStartNoOther() {
        let jobs = Jobs()
        let watch = Self.watch(jobs)
        for _ in 0..<100 { _ = watch.locked }
        #expect(jobs.scheduled == 1, "\(jobs.scheduled) reads were started for asks while one ran")
    }

    @Test func aChangeShowsOneAskLater() {
        let jobs = Jobs()
        jobs.set(false)
        let watch = Self.watch(jobs)
        _ = watch.locked
        jobs.runAll()
        jobs.set(true) // the screen locks
        #expect(watch.locked == false, "the ask answers the last read")
        jobs.runAll()
        #expect(watch.locked == true)
    }

    @Test func anUnreadableSessionStaysUnknown() {
        let jobs = Jobs()
        let watch = Self.watch(jobs)
        _ = watch.locked
        jobs.runAll()
        #expect(watch.locked == nil)
    }
}
#endif
