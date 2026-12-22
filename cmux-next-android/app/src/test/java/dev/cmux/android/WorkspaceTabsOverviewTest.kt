package dev.cmux.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceTabsOverviewTest {
    @Test
    fun overviewHeaderUsesTheMacNameAndRealTabCount() {
        val item = WorkspaceDemo.overviewItem(WorkspaceDemo.items.first())
        assertEquals("Aziz’s Mac Studio · 3 tabs", workspaceGridMacLine(item))
        assertEquals(listOf("agent", "terminal", "browser"), item.tabs.map { it.kind })
        assertEquals("Refactor transport layer", item.tabs.first().title)
        assertEquals("SwiftUI | Apple Developer Documentation", item.tabs.last().title)
        assertEquals("https://developer.apple.com/documentation/swiftui", item.tabs.last().url)
    }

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

    @Test
    fun pausedAndLockedCachesCancelWorkAndForgetPicturesBeforeResume() = runBlocking {
        val cache = WorkspaceStillCache<Int>()
        var reads = 0
        cache.capture("agent", this) { ++reads }
        assertEquals(0, reads)
        cache.setVisible(true)
        cache.capture("agent", this) { ++reads }
        assertEquals(1, cache["agent"])
        val cancelled = CompletableDeferred<Unit>()
        cache.capture("terminal", this) {
            try {
                awaitCancellation()
            } finally {
                cancelled.complete(Unit)
            }
        }
        cache.setVisible(false)
        cache.capture("browser", this) { ++reads }
        cache.setVisible(true)
        yield()
        assertTrue(cancelled.isCompleted)
        assertEquals(1, reads)
        for (id in listOf("terminal", "browser", "agent")) assertEquals(null, cache[id])
    }

    @Test
    fun livePreviewRefreshUsesTheSameEightSecondBackoffAsIos() {
        assertEquals(8_000L, WorkspaceTabPreviews.liveRefreshIntervalMs)
        assertTrue(WorkspaceTabPreviews.liveRefreshIntervalMs >= 500L)
        assertTrue(WorkspaceTabPreviews.liveRefreshIntervalMs <= 8_000L)
    }

    @Test
    fun previewEvictionReleasesClosedTabsAndRejectsLateReadback() = runBlocking {
        val cache = WorkspaceStillCache<String>()
        cache.setVisible(true)
        repeat(9) { i -> cache.capture("tab-$i", this) { "frame-$i" } }
        assertEquals(null, cache["tab-0"])
        assertEquals("frame-1", cache["tab-1"])
        val frame = CompletableDeferred<String>()
        cache.capture("tab-1", this) { frame.await() }
        cache.forget("tab-1")
        frame.complete("late")
        yield()
        assertEquals(null, cache["tab-1"])
        val frames = WorkspaceStillSource<Any>()
        frames.publish("tab-1", Any())
        frames.forget("tab-1")
        assertEquals(null, frames.take())
        assertEquals("frame-8", cache["tab-8"])
    }

    @Test
    fun cardShowsTheGroupThenTheMacScreenAndNeverAUsageEstimate() {
        val tab = WsTab("one", "zsh", "terminal", group = "Development", groupColor = "blue",
            groupIcon = "terminal", screenLabel = "Main")
        assertEquals(listOf(
            TabCardChip("Development", 0xff007affL, "terminal", false),
            TabCardChip("Main", 0x8c000000L, "square.stack", true),
        ), tab.cardChips())
        assertEquals(listOf("In tab group Development", "On Main"), tab.cardChips().map { it.accessibility })
        assertEquals(listOf("Main"), tab.copy(group = null).cardChips().map { it.title })
        assertTrue(tab.copy(group = null, screenLabel = null).cardChips().isEmpty())
        assertTrue(tab.copy(pinned = true).cardChips().isEmpty())
        assertEquals(listOf(tab), overviewRows(listOf(tab), "main", null, null))
    }

    @Test
    fun customColorAndPictureIconsMatchTheMacCardFallbacks() {
        val tab = WsTab("one", "shell", "terminal", group = "Design", groupColor = "#4499Af",
            groupIcon = "image:material")
        val chip = tab.cardChips().single()
        assertEquals(0xff4499afL, chip.color)
        assertEquals("photo", chip.icon)
        assertEquals("photo", tab.copy(groupIcon = "svg:icon").cardChips().single().icon)
        assertEquals(0xff8e8e93L, tab.copy(groupColor = "#XYZXYZ").cardChips().single().color)
        assertEquals("✨", tab.copy(groupIcon = "✨").cardChips().single().icon)
    }
}
