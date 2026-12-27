import Darwin
import Foundation
import Testing

nonisolated extension Process {
    /// Ends a test's child and returns once it is gone.
    ///
    /// Not `terminate()` and `waitUntilExit()`: that wait runs the calling thread's run loop with no limit, and an async
    /// test may call it on another thread than the one that started the child. The base suite sat in it for 306 s until
    /// the stall watch ended the shard (2026-12-24). This wait asks for the child itself and has a limit: a child that
    /// is still there is killed and fails its test by name.
    func endAndWait(within limit: TimeInterval = 10) {
        terminate()
        let deadline = Date(timeIntervalSinceNow: limit)
        while isRunning, Date() < deadline {
            usleep(5000)
        }
        guard isRunning else { return }

        kill(processIdentifier, SIGKILL)
        let killDeadline = Date(timeIntervalSinceNow: 1)
        while isRunning, Date() < killDeadline {
            usleep(5000)
        }
        Issue.record("\(executableURL?.lastPathComponent ?? "the child") did not end within \(limit) s of SIGTERM")
    }
}
