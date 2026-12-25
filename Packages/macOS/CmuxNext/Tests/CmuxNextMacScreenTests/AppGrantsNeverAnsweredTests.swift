import CmuxNextCompat
@testable import CmuxNextMacScreen
import Dispatch
import Foundation
import Testing

/// macOS answers what the app may do (Accessibility, Screen Recording) through a service of its own. cmux asks at
/// launch: while that service is stuck, the launch goes on and nobody is told that a permission is missing.
@MainActor @Suite(.timeLimit(.minutes(1))) struct AppGrantsNeverAnsweredTests {
    /// A permission check that does not return until the test lets it.
    nonisolated final class StuckCheck: Sendable {
        private let answers = DispatchSemaphore(value: 0)
        private let seen = Mutex<(asked: Bool, onMain: Bool, returned: Bool)>((false, false, false))

        var asked: Bool { seen.withLock { $0.asked } }
        var askedOnMain: Bool { seen.withLock { $0.onMain } }
        var returned: Bool { seen.withLock { $0.returned } }

        func check() -> Bool {
            seen.withLock { $0.asked = true; $0.onMain = $0.onMain || Thread.isMainThread }
            // Bounded, so a launch that waits for it fails this test instead of hanging the test run.
            _ = answers.wait(timeout: .now() + 10)
            seen.withLock { $0.returned = true }
            return false
        }

        func letItAnswer() { answers.signal() }
    }

    @Test func theLaunchGoesOnAndNoPermissionIsCalledMissing() async throws {
        let mac = StuckCheck()
        defer { mac.letItAnswer() }
        let shortcuts = MacScreenSystemShortcuts(host: MacScreenShareHost())
        shortcuts.isAppActive = { false }
        shortcuts.checkAccessibility = { mac.check() }
        shortcuts.enabled = true
        shortcuts.start()
        while !mac.asked {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(!mac.askedOnMain, "the main thread must never wait for macOS's permission service")
        #expect(!mac.returned, "the main thread went on while macOS had not answered")
        #expect(!shortcuts.needsAccessibility, "no answer is not a missing permission")
    }
}
