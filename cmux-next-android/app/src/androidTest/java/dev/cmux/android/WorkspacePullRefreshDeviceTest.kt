package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.abs
import kotlin.math.roundToInt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspacePullRefreshDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val row = "workspaces.row/studio/cmux"
    private val list = "workspaces.list"
    private val wheel = "workspaces.refresh.wheel"
    private val slot = "workspaces.refresh.slot"

    private fun node(tag: String) = ui.onNodeWithTag(tag, useUnmergedTree = true)
    private fun frame(tag: String) = node(tag).assertIsDisplayed().fetchSemanticsNode().boundsInRoot

    private fun withList(test: (Float) -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val saved = listOf("activeTeam", "workspaceMac.demo", "tab").associateWith { prefs.getString(it, null) }
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK or Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra("screen", "workspaces")
        }
        try {
            prefs.edit().apply { saved.keys.forEach { remove(it) } }.apply()
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitUntilAtLeastOneExists(hasTestTag(row), 15_000)
                node(row).assertIsDisplayed()
                ui.mainClock.autoAdvance = false
                try {
                    test(context.resources.displayMetrics.density)
                } finally {
                    ui.mainClock.autoAdvance = true
                }
            }
        } finally {
            prefs.edit().apply { saved.forEach { (key, value) -> putString(key, value) } }.apply()
        }
    }

    /** No material circle or shadow. A clear center, clear corners and visible ticks share
     * the same background as the rest of the gap, including while the wheel is spinning. */
    private fun assertWheelAlone() {
        ui.onAllNodesWithTag(wheel, useUnmergedTree = true).assertCountEquals(1)
        val gap = frame(slot)
        val spinner = frame(wheel)
        val first = frame(row)
        assertTrue(spinner.bottom <= gap.bottom + 1f)
        assertTrue(first.top >= gap.bottom - 1f)
        assertEquals(gap.center.x, spinner.center.x, 1.5f)
        val image = node(slot).captureToImage().toPixelMap()
        val x = (spinner.center.x - gap.left).roundToInt()
        val y = (spinner.center.y - gap.top).roundToInt()
        val radius = (spinner.width / 2).roundToInt()
        val clear = image[image.width / 8, y]
        assertEquals(clear, image[x, y])
        for (side in listOf(-1, 1)) {
            assertEquals(clear, image[x + side * radius, y - radius])
            assertEquals(clear, image[x + side * radius, y + radius])
            assertEquals(clear, image[x + side * (radius + 2), y])
        }
        assertTrue("wheel ticks painted", (y - radius until y).any { image[x, it] != clear })
    }

    @Test fun heldPullShowsOneBareWheelThenRestoresTheFirstRow() = withList { density ->
        val resting = frame(row)
        node(wheel).assertDoesNotExist()
        node(list).performTouchInput {
            down(Offset(width * .5f, height * .08f))
            repeat(12) { moveBy(Offset(0f, 19f * density)) }
        }
        ui.mainClock.advanceTimeBy(64)
        assertTrue(frame(slot).height >= 186f * density)
        node(wheel).assertContentDescriptionEquals("Refreshing workspaces")
        assertEquals(30f * density, frame(wheel).width, 1f)
        assertWheelAlone()
        // Continue the very same finger past the threshold, then leave it there.
        node(list).performTouchInput { moveBy(Offset(0f, 12f * density)) }
        ui.mainClock.advanceTimeBy(2_100)
        assertWheelAlone()
        node(list).performTouchInput { up() }
        ui.mainClock.advanceTimeBy(520)
        assertEquals(60f * density, frame(slot).height, 3f * density)
        assertEquals(60f * density, frame(row).top - resting.top, 3f * density)
        assertWheelAlone()
        ui.mainClock.advanceTimeBy(2_400)
        node(wheel).assertDoesNotExist()
        node(slot).assertDoesNotExist()
        assertTrue(abs(frame(row).top - resting.top) <= 1f)
        ui.onNodeWithText("Cancel").assertDoesNotExist()
    }

    @Test fun shortCancelledPullRestoresListWithoutArming() = withList { density ->
        val resting = frame(row)
        node(list).performTouchInput {
            down(Offset(width * .5f, height * .08f))
            repeat(4) { moveBy(Offset(0f, 12f * density)) }
        }
        ui.mainClock.advanceTimeBy(64)
        assertTrue(frame(slot).height < 56f * density)
        ui.onNodeWithContentDescription("Refreshing workspaces").assertDoesNotExist()
        assertWheelAlone()
        node(list).performTouchInput { up() }
        ui.mainClock.advanceTimeBy(96)
        node(wheel).assertDoesNotExist()
        node(slot).assertDoesNotExist()
        assertTrue(abs(frame(row).top - resting.top) <= 1f)
    }
}
