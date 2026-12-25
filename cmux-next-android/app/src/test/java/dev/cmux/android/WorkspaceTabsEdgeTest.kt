package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceTabsEdgeTest {
    @Test
    fun contentPagingOwnershipMatchesIosRegions() {
        assertTrue(WorkspaceContentPaging.allows("agent", false, false))
        assertTrue(WorkspaceContentPaging.allows("terminal", false, false))
        // The iOS Screen Sharing picker is a local tab with no Mac tab kind.
        // Page over the picker, but leave the viewer's own gestures alone.
        assertTrue(WorkspaceContentPaging.allows("screen-sharing", false, false))
        assertTrue(WorkspaceContentPaging.allows(null, false, false))
        assertFalse(WorkspaceSwipe.keepsDrag("screen-sharing", 200f, desktopPickerVisible = true))
        assertTrue(WorkspaceSwipe.keepsDrag("screen-sharing", 200f, desktopPickerVisible = false))
        assertFalse(WorkspaceContentPaging.allows("screen-sharing", false, true))
        assertFalse(WorkspaceContentPaging.allows("stream-browser", false, false))
        assertTrue(WorkspaceContentPaging.allows("stream-browser", true, false))
        assertTrue(WorkspaceContentPaging.allows("browser", true, false))
        assertFalse(WorkspaceContentPaging.allows("browser", false, false))
        assertFalse(WorkspaceContentPaging.allows("simulator", true, true))
        assertFalse(WorkspaceContentPaging.allows("terminal", false, true))
    }

    @Test
    fun contentPagingScrollerAndAccessibilityRespectEdges() {
        assertTrue(WorkspaceContentPaging.scrollerKeeps(2f, 0f, 100f, -10f))
        assertFalse(WorkspaceContentPaging.scrollerKeeps(100f, 0f, 100f, -10f))
        assertTrue(WorkspaceContentPaging.isSideways(10f, 4f))
        assertFalse(WorkspaceContentPaging.isSideways(4f, 10f))
        assertEquals(2, WorkspaceContentPaging.accessibilityTarget(true, 1, 4))
        assertEquals(0, WorkspaceContentPaging.accessibilityTarget(false, 1, 4))
        assertNull(WorkspaceContentPaging.accessibilityTarget(false, 0, 4))
    }

    @Test
    fun edgeBackOwnsOnlyLeadingStripAndOutwardMotion() {
        assertEquals(
            WorkspaceEdgeBackSwipe.Owner.Back,
            WorkspaceEdgeBackSwipe.owner(8f, 400f, canPop = true),
        )
        assertEquals(
            WorkspaceEdgeBackSwipe.Owner.Page,
            WorkspaceEdgeBackSwipe.owner(21f, 400f, canPop = true),
        )
        assertEquals(
            WorkspaceEdgeBackSwipe.Owner.PageHistory,
            WorkspaceEdgeBackSwipe.owner(8f, 400f, canPop = true, webPageHasHistory = true),
        )
        assertFalse(WorkspaceEdgeBackSwipe.shouldBegin(8f, 40f, 16f, 64f, 400f))
        assertTrue(WorkspaceEdgeBackSwipe.shouldBegin(8f, 40f, 42f, 46f, 400f))
        assertFalse(WorkspaceEdgeBackSwipe.shouldBegin(21f, 40f, 42f, 40f, 400f))
        assertTrue(
            WorkspaceEdgeBackSwipe.shouldBegin(
                392f, 40f, 358f, 46f, 400f, rightToLeft = true,
            ),
        )
    }

    @Test
    fun edgeBackRejectsUnavailableAndVerticalOrInwardDrags() {
        assertFalse(
            WorkspaceEdgeBackSwipe.shouldBegin(8f, 40f, 42f, 40f, 400f, canPop = false),
        )
        assertFalse(WorkspaceEdgeBackSwipe.shouldBegin(8f, 40f, 4f, 40f, 400f))
        assertFalse(WorkspaceEdgeBackSwipe.shouldBegin(8f, 40f, 12f, 80f, 400f))
        assertTrue(WorkspaceContentPaging.inLeadingEdge(19f, 400f, false))
        assertTrue(WorkspaceContentPaging.inLeadingEdge(381f, 400f, true))
        assertFalse(WorkspaceContentPaging.inLeadingEdge(20.1f, 400f, false))
    }
}
