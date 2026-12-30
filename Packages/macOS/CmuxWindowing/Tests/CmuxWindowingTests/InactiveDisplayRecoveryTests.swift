import Testing

@testable import CmuxWindowing

/// Lock/unlock recovery for windows macOS moves to another display while the
/// connected displays stay the same (issue #1620).
@Suite
struct InactiveDisplayRecoveryTests {
    private let docked = "uuid:BUILTIN@0,0,1512x982|uuid:EXTERNAL@-1920,0,1920x1080"
    private let laptopOnly = "uuid:BUILTIN@0,0,1512x982"
    /// The moment the session came back. Later moments are offsets from it,
    /// so no test waits on the clock.
    private let unlock = ContinuousClock.now

    // MARK: the headline sequence

    @Test
    func unlockAllowsRestoreUnderTheUnchangedSignature() {
        var recovery = InactiveDisplayRecovery()
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameInactive(signature: docked)
        // Still locked: macOS may move the window again before unlock.
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameActive(at: unlock)
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func framesAreNotRememberedFromLockUntilRecoveryEnds() {
        var recovery = InactiveDisplayRecovery()
        #expect(!recovery.blocksFrameCapture)

        recovery.sessionBecameInactive(signature: docked)
        #expect(recovery.blocksFrameCapture)

        // Unlocked, but the moved window has not been put back yet.
        recovery.sessionBecameActive(at: unlock)
        #expect(recovery.blocksFrameCapture)

        recovery.finish()
        #expect(!recovery.blocksFrameCapture)
        #expect(!recovery.allowsRestore(for: docked))
    }

    @Test
    func nothingRestoresWithoutALock() {
        var recovery = InactiveDisplayRecovery()
        let openedRecovery = recovery.sessionBecameActive(at: unlock)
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
        recovery.sessionBecameActive(at: unlock)

        let openedOnSecondLock = recovery.sessionBecameInactive(signature: laptopOnly)
        #expect(!openedOnSecondLock)
        #expect(recovery.phase == .inactive(signature: docked))
        #expect(!recovery.allowsRestore(for: docked))

        recovery.sessionBecameActive(at: unlock)
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func changedDisplaysAreLeftToTheConfigurationRestore() {
        var recovery = InactiveDisplayRecovery()
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)

        // The external is unplugged, or still waking: nothing is put back.
        #expect(!recovery.allowsRestore(for: laptopOnly))
        // Once it returns, the episode is still open for a late move.
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func unknownSignatureNeverRestores() {
        var recovery = InactiveDisplayRecovery()
        recovery.sessionBecameInactive(signature: nil)
        let openedRecovery = recovery.sessionBecameActive(at: unlock)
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
        recovery.sessionBecameActive(at: unlock)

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
        recovery.sessionBecameActive(at: unlock)
        recovery.recordRestore()

        // Displays wake after the unlock.
        recovery.sessionBecameActive(at: unlock + .seconds(1))
        #expect(recovery.phase == .recovering(signature: docked, restoresRemaining: 2))
    }

    @Test
    func restoreLimitIsAtLeastOne() {
        var recovery = InactiveDisplayRecovery(restoreLimit: 0)
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)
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

    // MARK: recovery window

    @Test
    func recoveryEndsOnItsOwnOnceTheWindowHasPassed() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)

        let endedEarly = recovery.expire(at: unlock + .seconds(9))
        #expect(!endedEarly)
        #expect(recovery.allowsRestore(for: docked))
        #expect(recovery.blocksFrameCapture)

        // The user never touched the app: stop waiting for them.
        let ended = recovery.expire(at: unlock + .seconds(10))
        #expect(ended)
        #expect(!recovery.allowsRestore(for: docked))
        #expect(!recovery.blocksFrameCapture)
    }

    @Test
    func lockedSessionNeverExpires() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)

        // Locked overnight: frames stay unremembered the whole time.
        let nextMorning = unlock + .seconds(43_200)
        let endedWhileLocked = recovery.expire(at: nextMorning)
        #expect(!endedWhileLocked)
        #expect(recovery.blocksFrameCapture)

        // The window counts from the unlock, not from the lock.
        recovery.sessionBecameActive(at: nextMorning)
        let endedRightAfterUnlock = recovery.expire(at: nextMorning + .seconds(5))
        #expect(!endedRightAfterUnlock)
        #expect(recovery.allowsRestore(for: docked))
    }

    @Test
    func eachReturnToTheSessionRestartsTheWindow() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)

        // The displays wake six seconds after the unlock.
        recovery.sessionBecameActive(at: unlock + .seconds(6))
        let endedOnTheFirstDeadline = recovery.expire(at: unlock + .seconds(12))
        #expect(!endedOnTheFirstDeadline)
        #expect(recovery.allowsRestore(for: docked))

        let endedOnTheSecondDeadline = recovery.expire(at: unlock + .seconds(16))
        #expect(endedOnTheSecondDeadline)
    }

    @Test
    func returnSignalAfterTheWindowDoesNotReopenTheRecovery() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)

        // A stray wake long after the unlock, with no lock in between.
        let reopened = recovery.sessionBecameActive(at: unlock + .seconds(600))
        #expect(!reopened)
        #expect(!recovery.allowsRestore(for: docked))
        #expect(!recovery.blocksFrameCapture)
    }

    @Test
    func lockingAgainInsideTheWindowKeepsFramesUnremembered() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)
        recovery.sessionBecameInactive(signature: docked)

        // The first unlock's deadline passes behind the lock screen.
        let endedWhileLocked = recovery.expire(at: unlock + .seconds(60))
        #expect(!endedWhileLocked)
        #expect(recovery.blocksFrameCapture)
    }

    @Test
    func lockAfterTheWindowOpensANewEpisode() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .seconds(10))
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)
        recovery.expire(at: unlock + .seconds(3_600))

        // Undocked an hour later, then locked: the new displays are pinned.
        let openedNewEpisode = recovery.sessionBecameInactive(signature: laptopOnly)
        #expect(openedNewEpisode)
        recovery.sessionBecameActive(at: unlock + .seconds(3_700))
        #expect(recovery.allowsRestore(for: laptopOnly))
        #expect(!recovery.allowsRestore(for: docked))
    }

    @Test
    func nothingExpiresWithoutARecovery() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .zero)
        let ended = recovery.expire(at: unlock + .seconds(60))
        #expect(!ended)
        #expect(recovery.phase == .idle)
    }

    @Test
    func zeroWindowEndsTheRecoveryAtTheNextCheck() {
        var recovery = InactiveDisplayRecovery(recoveryWindow: .zero)
        recovery.sessionBecameInactive(signature: docked)
        recovery.sessionBecameActive(at: unlock)
        #expect(recovery.allowsRestore(for: docked))

        let ended = recovery.expire(at: unlock)
        #expect(ended)
        #expect(!recovery.blocksFrameCapture)
    }
}
