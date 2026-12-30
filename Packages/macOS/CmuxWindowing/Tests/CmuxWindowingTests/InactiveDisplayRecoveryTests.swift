import Testing

@testable import CmuxWindowing

/// Lock/unlock recovery for windows macOS moves to another display while the
/// connected displays stay the same (issue #1620).
@Suite
struct InactiveDisplayRecoveryTests {
    private let docked = "uuid:BUILTIN@0,0,1512x982|uuid:EXTERNAL@-1920,0,1920x1080"
    private let laptopOnly = "uuid:BUILTIN@0,0,1512x982"

    // MARK: the headline sequence

    @Test
    func unlockAllowsRestoreUnderTheUnchangedSignature() {
        var recovery = InactiveDisplayRecovery()
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameInactive(signature: docked)
        // Still locked: macOS may move the window again before unlock.
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameActive()
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func framesAreNotRememberedFromLockUntilRecoveryEnds() {
        var recovery = InactiveDisplayRecovery()
        #expect(!recovery.blocksFrameCapture)

        recovery.sessionBecameInactive(signature: docked)
        #expect(recovery.blocksFrameCapture)

        // Unlocked, but the moved window has not been put back yet.
        recovery.sessionBecameActive()
        #expect(recovery.blocksFrameCapture)

        recovery.finish()
        #expect(!recovery.blocksFrameCapture)
        #expect(!recovery.allowsRestore(for: docked))
    }

    @Test
    func nothingRestoresWithoutALock() {
        var recovery = InactiveDisplayRecovery()
        let openedRecovery = recovery.sessionBecameActive()
        #expect(!openedRecovery)
        #expect(!recovery.allowsRestore(for: docked))
        #expect(!recovery.isRecovering)
        #expect(recovery.phase == .idle)
    }

    // MARK: episode boundaries

    @Test
    func onlyTheFirstInactiveSignalOpensTheEpisode() {
        var recovery = InactiveDisplayRecovery()
        let openedOnLock = recovery.sessionBecameInactive(signature: docked)
        // Display sleep after the lock, with the external already gone.
        let openedOnDisplaySleep = recovery.sessionBecameInactive(signature: laptopOnly)
        #expect(openedOnLock)
        #expect(!openedOnDisplaySleep)
        #expect(recovery.phase == .inactive(signature: docked))
    }

    @Test
    func lockingAgainBeforeTheUserInteractsKeepsThePinnedSignature() {
        var recovery = InactiveDisplayRecovery()
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive()

        let openedOnSecondLock = recovery.sessionBecameInactive(signature: laptopOnly)
        #expect(!openedOnSecondLock)
        #expect(recovery.phase == .inactive(signature: docked))
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameActive()
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func changedDisplaysAreLeftToTheConfigurationRestore() {
        var recovery = InactiveDisplayRecovery()
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive()

        // The external is unplugged, or still waking: nothing is put back.
        #expect(!recovery.allowsRestore(for: laptopOnly))
        // Once it returns, the episode is still open for a late move.
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func unknownSignatureNeverRestores() {
        var recovery = InactiveDisplayRecovery()
        recovery.sessionBecameInactive(signature: nil)
        let openedRecovery = recovery.sessionBecameActive()
        #expect(openedRecovery)
        #expect(!recovery.allowsRestore(for: docked))

        recovery.finish()
        #expect(recovery.phase == .idle)
    }

    // MARK: restore budget

    @Test
    func restoreBudgetEndsARunawayRecovery() {
        var recovery = InactiveDisplayRecovery(restoreLimit: 2)
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive()

        recovery.recordRestore()
        #expect(recovery.allowsRestore(for: docked))

        // Something keeps moving the window away: stop putting it back.
        recovery.recordRestore()
        #expect(recovery.phase == .idle)
        #expect(!recovery.allowsRestore(for: docked))
    }

    @Test
    func eachReturnToTheSessionRefillsTheRestoreBudget() {
        var recovery = InactiveDisplayRecovery(restoreLimit: 2)
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive()
        recovery.recordRestore()

        // Displays wake after the unlock.
        recovery.sessionBecameActive()
        #expect(recovery.phase == .recovering(signature: docked, restoresRemaining: 2))
    }

    @Test
    func restoreLimitIsAtLeastOne() {
        var recovery = InactiveDisplayRecovery(restoreLimit: 0)
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive()
        #expect(recovery.allowsRestore(for: docked))
        recovery.recordRestore()
        #expect(recovery.phase == .idle)
    }

    @Test
    func restoresOutsideARecoveryAreIgnored() {
        var recovery = InactiveDisplayRecovery()
        recovery.recordRestore()
        #expect(recovery.phase == .idle)

        recovery.sessionBecameInactive(signature: docked)
        recovery.recordRestore()
        #expect(recovery.phase == .inactive(signature: docked))
    }
}
