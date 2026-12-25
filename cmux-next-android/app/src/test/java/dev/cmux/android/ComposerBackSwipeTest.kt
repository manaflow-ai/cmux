package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ComposerBackSwipeTest {
    @Test fun progressClampsAndMovesTheWholePageByItsWidth() {
        assertEquals(0f, ComposerBackSwipe.clampedProgress(-.4f), 0f)
        assertEquals(1f, ComposerBackSwipe.clampedProgress(1.4f), 0f)
        assertEquals(180f, ComposerBackSwipe.translation(.45f, 400f), .001f)
        assertEquals(0f, ComposerBackSwipe.translation(.5f, 0f), 0f)
    }

    @Test fun platformCompletionCommitsAtOrPastHalfway() {
        assertFalse(ComposerBackSwipe.commits(.49f))
        assertTrue(ComposerBackSwipe.commits(.5f))
        assertTrue(ComposerBackSwipe.commits(1.1f))
    }

    @Test fun cancelledProgressReturnsToRestWithoutChangingCommitState() {
        val state = ComposerBackSwipeState()
        state.onSizeChanged(androidx.compose.ui.unit.IntSize(400, 800))
        state.onProgress(.37f)
        assertEquals(148f, ComposerBackSwipe.translation(state.progress, state.widthPx), .001f)
        state.reset()
        assertEquals(0f, state.progress, 0f)
        assertEquals(400f, state.widthPx, 0f)
    }
}
