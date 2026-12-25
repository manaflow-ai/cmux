import CmuxNextCompat
import CmuxNextDaemon
@testable import CmuxNextMacScreen
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Dispatch
import Testing

/// What cmux makes of macOS's answer about its own grants, and of none.
@MainActor @Suite(.timeLimit(.minutes(1))) struct AppGrantsAnswerTests {
    private static func shortcuts(_ check: @escaping @Sendable () -> Bool, call: SystemServiceCall? = nil) -> MacScreenSystemShortcuts {
        let shortcuts = MacScreenSystemShortcuts(host: MacScreenShareHost())
        shortcuts.isAppActive = { false }
        shortcuts.checkAccessibility = check
        if let call { shortcuts.accessibilityCall = call }
        return shortcuts
    }

    @Test func onlyAnAnswerOfNoAsksForAccessibility() async {
        let granted = Mutex(false)
        let shortcuts = Self.shortcuts { granted.withLock { $0 } }
        shortcuts.enabled = true
        #expect(shortcuts.accessibility == nil)
        #expect(!shortcuts.needsAccessibility)
        await shortcuts.refreshAccessibility().value
        #expect(shortcuts.accessibility == false)
        #expect(shortcuts.needsAccessibility)
        granted.withLock { $0 = true }
        await shortcuts.refreshAccessibility().value
        #expect(shortcuts.accessibilityGranted)
        #expect(!shortcuts.needsAccessibility)
    }

    /// A no that macOS no longer confirms is not repeated; a yes stays until macOS says otherwise.
    @Test(arguments: [false, true])
    func anUnansweredCheckNeverClaimsAMissingPermission(before: Bool) async throws {
        let answers = DispatchSemaphore(value: 0), stuck = Mutex(false)
        defer { answers.signal() }
        let clock = ManualClock()
        let shortcuts = Self.shortcuts({
            if stuck.withLock({ $0 }) { answers.wait() }
            return before
        }, call: SystemServiceCall(owner: "test.accessibilityCall", limit: .seconds(5), clock: clock))
        shortcuts.enabled = true
        await shortcuts.refreshAccessibility().value
        #expect(shortcuts.accessibility == before)
        stuck.withLock { $0 = true }
        let unanswered = shortcuts.refreshAccessibility()
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        await unanswered.value
        #expect(shortcuts.accessibility == (before ? true : nil))
        #expect(!shortcuts.needsAccessibility)
    }

    @Test func theDaemonIsToldNothingWithoutAnAnswer() async throws {
        let answers = DispatchSemaphore(value: 0)
        defer { answers.signal() }
        let clock = ManualClock()
        let service = CmuxRemoteService(connection: { nil })
        service.readAppPermissions = { .init(screenRecording: true, accessibility: false) }
        #expect(await service.currentAppPermissions() == .init(screenRecording: true, accessibility: false))
        service.appPermissionsCall = SystemServiceCall(owner: "test.appGrantsCall", limit: .seconds(5), clock: clock)
        service.readAppPermissions = {
            answers.wait()
            return .init(screenRecording: false, accessibility: false)
        }
        async let unanswered = service.currentAppPermissions()
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        #expect(await unanswered == nil)
    }
}
