package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceTabsOverviewTest {
    @Test
    fun pinnedRowsPrecedeRegularRowsWithoutChangingTheirRelativeOrder() {
        val input = listOf(
            WsTab("a", "Preview", "browser", pane = "left"),
            WsTab("b", "zsh", "terminal", group = "Deploy", pane = "left", pinned = true),
            WsTab("c", "Resolve conflicts", "agent", group = "Deploy", pane = "right"),
            WsTab("d", "Notes", "agent", pane = "right", pinned = true),
        )
        fun ids(term: String = "", group: String? = null, pane: String? = null) =
            overviewRows(input, term, group, pane).map { it.id }

        assertEquals(listOf("b", "d", "a", "c"), ids())
        assertEquals(listOf("b", "c"), ids("  dePLoy "))
        assertEquals(listOf("c"), ids(group = "Deploy", pane = "right"))
        assertEquals(listOf("d", "c"), ids("AGENT"))
        assertEquals(emptyList<String>(), ids("notes", "Deploy"))
        assertEquals(emptyList<String>(), ids(group = "Gone"))
        assertEquals(listOf("a", "b", "c", "d"), input.map { it.id })
    }

    @Test
    fun swipeReleaseMatchesTabsKitProjectionAndVelocity() {
        assertFalse(closeGridCard(-100f, -70f, 177f))
        assertTrue(closeGridCard(-100f, -190f, 177f))
        assertFalse(closeGridCard(-60f, -200f, 177f))
        assertTrue(closeGridCard(-60f, -225f, 177f))
        assertTrue(closeGridCard(-144f, 0f, 200f))
        assertFalse(closeGridCard(-150f, 225f, 200f))
        assertFalse(closeGridCard(30f, -400f, 200f))
        assertFalse(closeGridCard(-150f, -400f, 0f))
    }

    @Test
    fun streamingFramesAreReadOnlyOnceAtDeparture() {
        val frames = WorkspaceStillSource<() -> Int>()
        var reads = 0
        fun frame(token: Int) = { reads++; token }
        val old = frame(0)
        frames.publish("agent", old)
        repeat(400) { index -> frames.publish("agent", frame(index + 1)) }
        assertEquals(0, reads)
        val (tab, read) = requireNotNull(frames.take())
        assertEquals("agent", tab)
        assertEquals(400, read())
        assertEquals(1, reads)
        assertEquals(null, frames.take())
        val other = frame(401)
        frames.publish("terminal", other)
        frames.detach(old)
        assertEquals("terminal", frames.take()?.first)
        frames.publish("terminal", other)
        frames.detach(other)
        assertEquals(null, frames.take())
        assertEquals(1, reads)
    }

    @Test
    fun pinchDefersToZoomedContentAndCanReverseBeforeRelease() {
        fun gesture(zoomed: Boolean, vararg spans: Float) =
            WorkspaceGridPinch(100f, zoomed).also { spans.forEach(it::move) }
        assertFalse(gesture(true, 90f, 40f).commit(-3f))
        assertFalse(gesture(false, 101f, 65f).commit(-3f))
        assertFalse(gesture(false, 98f).engaged)
        assertFalse(gesture(false, 91f).commit(0f))
        assertFalse(gesture(false, 58f, 94f).commit(1f))
        assertTrue(gesture(false, 93f, 68f).commit(0f))
        assertTrue(gesture(false, 86f).commit(-1f))
        assertFalse(gesture(false, 44f).commit(3f))
    }
}
