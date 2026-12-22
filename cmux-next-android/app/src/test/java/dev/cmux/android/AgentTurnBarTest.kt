package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AgentTurnBarTest {
    @Test fun previousRevealsClippedPromptAndNeverWraps() {
        assertEquals(1, turnTarget(3, 1, clipped = true, forward = false))
        assertEquals(0, turnTarget(3, 1, clipped = false, forward = false))
        assertNull(turnTarget(3, 0, clipped = false, forward = false))
        assertNull(turnTarget(3, null, clipped = false, forward = false))
    }

    @Test fun nextSkipsCurrentPromptAndStartsAtFirstWhenAboveAllBookmarks() {
        assertEquals(2, turnTarget(3, 1, clipped = true, forward = true))
        assertEquals(0, turnTarget(3, null, clipped = false, forward = true))
        assertNull(turnTarget(3, 2, clipped = true, forward = true))
        assertNull(turnTarget(0, null, clipped = false, forward = true))
    }
}
