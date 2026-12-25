package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class WorkspaceTabsQuickSlideTest {
    @Test fun dockedCardIsClampedAndScalesWithoutJump() {
        val card = WorkspaceQuickSlideSize(190f, 300f)
        val left = WorkspaceQuickSlideLanding.dockedCard(0f, 80f, card, 400f, 700f, 0f)
        val right = WorkspaceQuickSlideLanding.dockedCard(400f, 80f, card, 400f, 700f, 0f)
        assertEquals(25.3f, left.left, .001f)
        assertEquals(374.7f, right.right, .001f)
        assertEquals(163.4f, left.width, .001f)
        assertTrue(left.bottom < 700f)
        val closed = WorkspaceQuickSlideLanding.dockedCard(200f, 80f, card, 400f, 700f, 0f)
        val open = WorkspaceQuickSlideLanding.dockedCard(200f, 80f, card, 400f, 700f, 1f)
        assertEquals(200f, closed.left + closed.width / 2f, .001f)
        assertEquals(200f, open.left + open.width / 2f, .001f)
        assertTrue(open.width > closed.width)
    }

    @Test fun landingInterpolatesEveryEdgeAndTimingHasExactEnds() {
        val from = WorkspaceQuickSlideRect(10f, 40f, 110f, 200f)
        val to = WorkspaceQuickSlideRect(0f, 0f, 400f, 800f)
        assertEquals(from, WorkspaceQuickSlideLanding.rect(from, to, 0f))
        assertEquals(to, WorkspaceQuickSlideLanding.rect(from, to, 1f))
        val mid = WorkspaceQuickSlideLanding.rect(from, to, .5f)
        assertEquals(5f, mid.left, .001f)
        assertEquals(255f, mid.right, .001f)
        assertEquals(0f, WorkspaceQuickSlideLanding.timing(0f), .00001f)
        assertEquals(1f, WorkspaceQuickSlideLanding.timing(1f), .00001f)
        assertTrue(WorkspaceQuickSlideLanding.timing(.25f) < WorkspaceQuickSlideLanding.timing(.5f))
        assertTrue(WorkspaceQuickSlideLanding.timing(.5f) < WorkspaceQuickSlideLanding.timing(.75f))
    }

    @Test fun fisheyePreservesOrderAndFocusRubberBand() {
        val dock = WorkspaceQuickSlideFisheye.make(12, 16f, 368f)
        val focus = 190f
        val centers = (0 until 12).map { dock.item(it, focus).first }
        assertTrue(centers.zipWithNext().all { (a, b) -> b > a })
        assertEquals(190f, dock.focusForFinger(190f), .001f)
        assertTrue(dock.focusForFinger(0f) > dock.track.center(0) - dock.track.center(0) * .26f)
        assertTrue(dock.item(5, focus).second >= dock.baseTile)
    }

    @Test fun previewBudgetNeverExceedsConfiguredBytesAfterRounding() {
        val card = WorkspaceQuickSlideSize(190f, 300f)
        val scale = WorkspaceQuickSlidePreviewBudget.scale(50, card, 3f)
        assertTrue(scale in .75f..2f)
        val cost = WorkspaceQuickSlidePreviewBudget.cost(50, card, scale)
        // ceil rounding may exceed by at most one pixel per dimension per still.
        val bound = 24 * 1024 * 1024 + 50 * (kotlin.math.ceil(card.width * scale).toInt() + kotlin.math.ceil(card.height * scale).toInt()) * 4
        assertTrue(cost <= bound)
        assertTrue(abs(WorkspaceQuickSlideLanding.contentScale(95f, 380f) - .25f) < .001f)
    }

    @Test fun firstMiddleAndLastLandMonotonicallyAcrossEveryFrame() {
        val page = WorkspaceQuickSlideRect(0f, 0f, 394f, 791f)
        for (count in listOf(12, 50)) {
            val lens = WorkspaceQuickSlideFisheye.make(count, 12f, 370f)
            for (index in listOf(0, count / 2, count - 1)) {
                val card = WorkspaceQuickSlideLanding.dockedCard(
                    lens.track.center(index), 76f,
                    WorkspaceQuickSlideLanding.cardSize(page.width, page.height),
                    page.width, page.height - 8f, 1f,
                )
                var previous = card
                for (frame in 0..48) {
                    val progress = WorkspaceQuickSlideLanding.timing(frame / 48f)
                    val current = WorkspaceQuickSlideLanding.rect(card, page, progress)
                    assertTrue(current.left <= previous.left && current.left >= page.left)
                    assertTrue(current.top <= previous.top && current.top >= page.top)
                    assertTrue(current.right >= previous.right && current.right <= page.right)
                    assertTrue(current.bottom >= previous.bottom && current.bottom <= page.bottom)
                    previous = current
                }
                assertEquals(0f, page.edgeDistance(previous), .001f)
            }
        }
    }

    @Test fun cancelledDragClearsThePreviewAndSelectionKeepsTheLiftedCard() {
        val dock = WorkspaceQuickDock()
        dock.hover("last")
        dock.hover(null)
        assertEquals(null, dock.hovering)
        assertEquals(null, dock.landing)
        dock.hover("middle")
        dock.select("middle")
        dock.hover(null)
        assertEquals("middle", dock.landing)
        dock.hover("first")
        assertEquals(null, dock.landing)
        dock.clear()
        assertEquals(null, dock.hovering)
        assertEquals(null, dock.landing)
    }
}
