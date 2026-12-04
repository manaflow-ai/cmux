#if os(macOS)
@testable import CmuxNextCompat
import Foundation
import Testing

/// `ScreenLockWatch`: Update When Idle asks the screen lock once a second while an update waits, so a read never
/// asks the window server on the caller's thread (Sentry NEXT Nightly 2026-12-03: `SLSessionCopyCurrentDictionary <
/// UpdateIdleGate.screenLocked` stalled main 340-670 ms). The session is read once, off the caller; the system's
/// lock announcements keep the value after that.
struct ScreenLockWatchTests {
    /// The read jobs the watch scheduled, run when the test says.
    nonisolated final class Jobs: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [@Sendable () -> Void] = []
        private(set) var reads = 0

        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { pending.append(job) } }
        func read(_ value: Bool?) -> Bool? { lock.withLock { reads += 1 }; return value }
        func runAll() {
            let jobs = lock.withLock { () -> [@Sendable () -> Void] in defer { pending = [] }; return pending }
            jobs.forEach { $0() }
        }
    }

    @Test func aReadNeverAsksTheSessionOnTheCaller() {
        let jobs = Jobs()
        let watch = ScreenLockWatch(read: { jobs.read(true) }, schedule: { jobs.add($0) })
        // The first read starts the watch and answers unknown: nothing ran on this thread.
        #expect(watch.locked == nil)
        #expect(jobs.reads == 0)
        jobs.runAll()
        #expect(watch.locked == true)
        // Every later read is the kept value: the session is read once.
        for _ in 0..<100 { _ = watch.locked }
        jobs.runAll()
        #expect(jobs.reads == 1)
    }

    @Test func anAnnouncementKeepsTheLockAndWinsOverALateFirstRead() {
        let jobs = Jobs()
        let watch = ScreenLockWatch(read: { jobs.read(true) }, schedule: { jobs.add($0) })
        #expect(watch.locked == nil)
        watch.heard(locked: false)
        // The first read finishes after the unlock was announced: the announcement stands.
        jobs.runAll()
        #expect(watch.locked == false)
        watch.heard(locked: true)
        #expect(watch.locked == true)
        #expect(jobs.reads == 1)
    }

    @Test func anUnreadableSessionStaysUnknown() {
        let jobs = Jobs()
        let watch = ScreenLockWatch(read: { jobs.read(nil) }, schedule: { jobs.add($0) })
        _ = watch.locked
        jobs.runAll()
        #expect(watch.locked == nil)
    }
}
#endif
