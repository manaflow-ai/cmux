import AppKit
import CmuxNextCompat
@testable import CmuxNextDaemonRecovery
import Testing

@MainActor @Suite struct DaemonRecoveryControlsCacheTests {
    @MainActor
    private final class StubRecovery: DaemonRecoveryControlling {
        var canRetry = true
        var offersRestart = true
        var isRestarting = false
        var startFailure: DaemonStartFailure?
        var startFailurePersists = false
        var requestedRestartFailed = false
        var restartFailure: String?
        var restoring: RestoreProgressReport?
        nonisolated var restartsUnresponsiveOwner: @Sendable () -> Bool {
            get { { false } }
            set {}
        }
        var refusalCopy: DaemonRecoveryRefusalCopy = DaemonRecoveryStrings.defaultRefusals
        func retryNow() {}
        func restart(automatic: Bool) async -> Bool { true }
    }

    @Test func cachesControlRefreshAndThemeColorAcrossRepeatedUpdates() {
        let recovery = StubRecovery()
        let controls = DaemonRecoveryControls(recovery: recovery)
        var colorApplies = 0
        var refreshApplies = 0
        controls.onApplyColors = { colorApplies += 1 }
        controls.onRefreshControls = { refreshApplies += 1 }

        // Repeated identical appearance, window, and refresh calls hit caches.
        controls.viewDidChangeEffectiveAppearance()
        controls.viewDidMoveToWindow()
        controls.refresh()
        controls.isOffered = false
        #expect(colorApplies == 0)
        #expect(refreshApplies == 0)

        // Offering controls invalidates refresh cache once.
        controls.isOffered = true
        #expect(refreshApplies == 1)
        #expect(!controls.isHidden)

        controls.isOffered = true
        controls.refresh()
        #expect(refreshApplies == 1)

        // Changing recovery state invalidates refresh cache.
        recovery.isRestarting = true
        controls.refresh()
        #expect(refreshApplies == 2)

        controls.refresh()
        #expect(refreshApplies == 2)
    }
}
