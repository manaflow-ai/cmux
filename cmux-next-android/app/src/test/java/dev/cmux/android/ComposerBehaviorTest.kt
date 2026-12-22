package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ComposerBehaviorTest {
    /** FlowSuite: composer-pull-follows-finger. The same ownership rule is
     * shared by Chief and terminal bars. */
    @Test fun composerPullFollowsMostlyDownwardFingerWhileKeyboardIsVisible() {
        assertTrue(ComposerBehavior.acceptsPull(true, 2f, 20f))
        assertEquals(40f, ComposerBehavior.offsetForPull(40f, 100f), 0f)
    }

    @Test fun pullNeedsMostlyDownwardGestureAndKeyboard() {
        assertFalse(ComposerBehavior.acceptsPull(false, 0f, 30f))
        assertFalse(ComposerBehavior.acceptsPull(true, 30f, 20f))
        assertFalse(ComposerBehavior.acceptsPull(true, 0f, 30f, textCanScrollUp = true))
        assertFalse(ComposerBehavior.acceptsPull(true, 0f, 30f, hasSelection = true))
        assertTrue(ComposerBehavior.acceptsPull(true, 4f, 30f))
        assertEquals(60f, ComposerBehavior.offsetForPull(60f, 120f), 0f)
        assertEquals(120f, ComposerBehavior.offsetForPull(300f, 120f), 0f)
        assertEquals(108f, ComposerBehavior.keyboardTopUnderFinger(80f, 28f, 108f), 0f)
    }

    @Test fun cancelledPopHoldsUntilKeyboardReturnsThenTimesOut() {
        val hold = ComposerKeyboardPopHold()
        hold.beginPop(100)
        assertTrue(hold.isHolding)
        assertTrue(hold.shouldHold(250))
        hold.endPop(cancelled = true, nowMs = 200)
        assertTrue(hold.isHolding)
        assertTrue(hold.shouldHold(300))
        assertFalse(hold.shouldHold(751))
        assertFalse(hold.isHolding)
    }

    @Test fun completedPopReleasesImmediatelyAndCancelledReturnDoesNotStick() {
        val hold = ComposerKeyboardPopHold()
        hold.beginPop(0)
        hold.endPop(cancelled = false, nowMs = 20)
        assertFalse(hold.shouldHold(21))
        hold.beginPop(100)
        hold.endPop(cancelled = true, nowMs = 110)
        assertTrue(hold.shouldHold(200))
        assertFalse(hold.shouldHold(751))
    }
}
