package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.abs
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceTabsOverviewDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    // The same conversation can be pushed from Feed or hosted in a workspace.
    // These tests compare real tab previews, so request the workspace host explicitly.
    private fun launch(scene: String, theme: String = "dark", test: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val tab = prefs.getString("tab", null)
        val embedding = "demo.embedAgentInWorkspace"
        val oldEmbedding = prefs.all[embedding] as? Boolean
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        try {
            prefs.edit().putBoolean(embedding, true).apply()
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                compose.waitUntilAtLeastOneExists(
                    hasTestTag(if (scene in listOf("overview", "group")) "workspace.tabs.grid" else "workspace.tabs.page"),
                    15_000,
                )
                test(scenario)
            }
        } finally {
            val restore = prefs.edit().putString("tab", tab)
            if (oldEmbedding == null) restore.remove(embedding) else restore.putBoolean(embedding, oldEmbedding)
            restore.apply()
        }
    }

    private fun node(tag: String) = compose.onNodeWithTag(tag, useUnmergedTree = true)
    private fun frame(tag: String) = node(tag).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
    private fun openOverview() {
        compose.onNodeWithContentDescription("Tab overview").performClick()
        compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 5_000)
    }

    @Test fun bottomBarKeepsTheCountCenteredAndMoreAtTheTop() {
        val key = "devswitch.shell.toolbarPlacement"
        val previous = prefs.getString(key, null)
        try {
            for (placement in listOf("top", "bottom")) {
                prefs.edit().putString(key, placement).apply()
                launch("tabs") {
                    openOverview()
                    val grid = frame("workspace.tabs.grid")
                    val add = frame("workspace.grid.new")
                    val done = frame("workspace.grid.done")
                    val count = frame("workspace.grid.count")
                    val more = frame("workspace.grid.more")
                    assertEquals(grid.center.x, frame("workspace.grid.title").center.x, 2f)
                    assertEquals(grid.center.x, count.center.x, 2f)
                    assertEquals(grid.right - done.center.x, add.center.x - grid.left, 2f)
                    assertEquals(add.center.y, count.center.y, 2f)
                    assertEquals(add.center.y, done.center.y, 2f)
                    assertTrue(add.center.y > grid.top + grid.height * .75f)
                    assertTrue(more.center.y < grid.top + grid.height * .25f)
                    val size = WorkspaceDemo.items.first().tabs.size
                    compose.onNodeWithText("$size Tabs").assertIsDisplayed()
                    compose.onNodeWithContentDescription("Search Tabs").performClick()
                    compose.onNode(hasSetTextAction()).performTextInput("zsh")
                    compose.onNodeWithText("1 Tab").assertIsDisplayed()
                }
            }
        } finally {
            prefs.edit().putString(key, previous).apply()
        }
    }

    // Compare the actual page and its frozen, top-aligned thumbnail at corresponding
    // points. Tile averages tolerate antialiasing but reject a glyph or a blank card.
    private fun comparePageAndCard(page: ImageBitmap, image: ImageBitmap) {
        val live = page.toPixelMap()
        val card = image.toPixelMap()
        val scale = page.width.toFloat() / image.width
        val tiles = mutableListOf<Pair<Float, Float>>()
        val height = minOf(image.height, (page.height / scale).toInt())
        val side = (image.width / 20).coerceAtLeast(4)
        for (y in side until height - side step side) {
            for (x in side until image.width - side step side) {
                // Ignore the card's own close glyph and rounded corners.
                if (x > image.width * .72f && y < image.width * .28f) continue
                var fromPage = 0f
                var fromCard = 0f
                for (dy in 0 until side) for (dx in 0 until side) {
                    val a = live[((x + dx) * scale).toInt(), ((y + dy) * scale).toInt()]
                    val b = card[x + dx, y + dy]
                    fromPage += a.red + a.green + a.blue
                    fromCard += b.red + b.green + b.blue
                }
                tiles += fromPage / (3 * side * side) to fromCard / (3 * side * side)
            }
        }
        assertTrue(tiles.size > 16)
        val mean = tiles.map { it.first }.average()
        val signal = tiles.sumOf { abs(it.first - mean) }
        val error = tiles.sumOf { abs(it.first - it.second).toDouble() }
        assertTrue("The agent page must contain text and controls", signal > .2)
        assertTrue("Card drift $error for page variation $signal", error < .55 * signal)
    }

    private fun awaitPicture(id: String): SemanticsNodeInteraction {
        val tag = "workspace.grid.image.$id"
        compose.waitUntil(10_000) {
            compose.onAllNodesWithTag(tag, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
        }
        return node(tag).assertIsDisplayed()
    }

    @Test fun agentPicturesUseTheLiveTranscriptWidthInBothThemes() {
        for (theme in listOf("light", "dark")) {
            for (scene in listOf("tabs", "agent-tools", "agent-markdown", "agent-error", "agent-incoming")) {
                launch(scene, theme) {
                    compose.waitForIdle()
                    val page = node("workspace.tabs.page").captureToImage()
                    openOverview()
                    val card = awaitPicture("cmux-agent").captureToImage()
                    comparePageAndCard(page, card)
                }
            }
        }
    }

    @Test fun movingViewsBecomeStillPicturesWhenTheGridOpens() {
        for ((scene, id) in listOf(
            "agent-streaming" to "cmux-agent", "agent-loading" to "cmux-agent",
            "terminal" to "cmux-terminal", "browser" to "cmux-browser", "simulator" to "cmux-simulator",
        )) {
            launch(scene) {
                openOverview()
                val image = awaitPicture(id)
                val a = image.captureToImage().toPixelMap()
                compose.mainClock.advanceTimeBy(1200L)
                val b = image.captureToImage().toPixelMap()
                assertEquals(a.width, b.width)
                assertEquals(a.height, b.height)
                var changes = 0
                for (y in 0 until a.height step 3) for (x in 0 until a.width step 3) {
                    if (a[x, y] != b[x, y]) changes++
                }
                assertEquals("A frozen $scene card must not keep animating", 0, changes)
            }
        }
    }

    @Test fun shortPinchKeepsEditorFocusAndCommittedPinchReleasesIt() = launch("tabs") {
        compose.onNodeWithTag("agent.composer.collapsed").performClick()
        val editor = hasTestTag("agent.composer.field") and hasSetTextAction()
        compose.waitUntilAtLeastOneExists(editor and isFocused(), 10_000)
        compose.onNode(editor).assertIsFocused()
        fun pinchTo(factor: Float) = node("workspace.tabs.page").performTouchInput {
            val delta = Offset(width * .3f, 0f)
            // Each pointer moves towards the same fixed midpoint. Crossing the
            // fingers would end at the original span and cancel both pinches.
            pinch(
                start0 = center - delta, end0 = center - delta * factor,
                start1 = center + delta, end1 = center + delta * factor,
                durationMillis = 420L,
            )
        }
        pinchTo(.91f)
        compose.onNodeWithTag("workspace.tabs.grid").assertDoesNotExist()
        node("workspace.tabs.page").assertIsDisplayed()
        compose.onNode(editor).assertIsFocused()
        pinchTo(.45f)
        compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 5_000)
        compose.onNodeWithTag("workspace.tabs.grid").assertIsDisplayed()
        node("workspace.tabs.page").assertDoesNotExist()
        compose.onNode(hasSetTextAction() and isFocused()).assertDoesNotExist()
    }

    @Test fun mountedPageCanLoseAllItsActionsAndRegainThem() = launch("tabs") { scenario ->
        val store = WorkspaceQuickActions()
        val tab = WsTab("page", "Browser", "browser")
        val available = mutableStateOf(true)
        var reloaded = false
        scenario.onActivity { activity ->
            activity.setContent {
                CompositionLocalProvider(LocalWorkspaceQuickActions provides store, LocalWorkspaceTab provides tab) {
                    WorkspacePageActionList(
                        if (available.value) listOf("Reload" to { reloaded = true }, "Find…" to {}) else emptyList()
                    )
                }
            }
        }
        compose.waitForIdle()
        repeat(3) {
            compose.runOnIdle {
                assertEquals(listOf("Reload", "Find…"), store[tab.id].map { it.first })
                store[tab.id].first().second.invoke()
                assertTrue(reloaded)
                reloaded = false
                available.value = false
            }
            compose.runOnIdle {
                assertTrue(store[tab.id].isEmpty())
                available.value = true
            }
        }
    }

    @Test fun selectionTracksTabIdsAndReusesCloseButtonFramesAfterResize() = launch("overview") { scenario ->
        // Vary available width without changing device or desktop settings.
        val narrow = mutableStateOf(false)
        val item = WorkspaceDemo.items.first()
        val settings = prefs
        scenario.onActivity { host ->
            host.setContent {
                MaterialTheme {
                    CompositionLocalProvider(LocalPrefs provides settings, LocalDemo provides true) {
                        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                            Box(if (narrow.value) Modifier.width(320.dp) else Modifier.fillMaxSize()) {
                                WorkspaceTabGrid(item, null, {}, {}, { _, _ -> }, {}, {}, {}, onCloseMany = {})
                            }
                        }
                    }
                }
            }
        }
        val ids = item.tabs.take(2).map { it.id }
        fun frames(): List<Rect> = ids.map { frame("workspace.grid.badge.$it") }
        val before = frames()
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Select Tabs").assertIsDisplayed()
        compose.onNodeWithText("Panes").assertDoesNotExist()
        compose.onNodeWithText("Screens").assertDoesNotExist()
        compose.onNodeWithText("Select Tabs").performClick()
        assertEquals(before, frames())
        for (id in ids) node("workspace.grid.card.$id").performClick().assertIsSelected()
        compose.runOnIdle { narrow.value = true }
        val after = frames()
        for (id in ids) node("workspace.grid.card.$id").assertIsSelected().performClick().assertIsNotSelected()
        compose.onNodeWithContentDescription("Done").performClick()
        assertEquals(after, frames())
        assertEquals(after.first().top, after.last().top, 1f)
    }

    @Test fun overviewCloseActionExtendsBeyondTheVisibleBadge() = launch("overview") {
        val tab = WorkspaceDemo.items.first().tabs.first()
        val badge = frame("workspace.grid.badge.${tab.id}")
        val button = compose.onNodeWithContentDescription("Close ${tab.title}").assertIsDisplayed()
            .fetchSemanticsNode().boundsInRoot
        assertTrue("Close must remain a separate touch target", button.width > 2 * badge.width &&
            button.height > 2 * badge.height && button.contains(badge.center))
    }

    @Test fun groupCardsStackAboveTheScreenAndLeaveTheCloseTargetFree() {
        val id = WorkspaceDemo.items.first().tabs.first().id
        for (theme in listOf("light", "dark")) launch("group", theme) {
            val group = frame("workspace.grid.group.$id")
            val screen = frame("workspace.grid.screen.$id")
            val close = frame("workspace.grid.badge.$id")
            assertTrue(group.bottom <= screen.top)
            assertEquals(group.left, screen.left, 1f)
            assertTrue(group.right <= close.left)
            node("workspace.grid.group.$id").assertContentDescriptionEquals("In tab group Development")
            node("workspace.grid.screen.$id").assertContentDescriptionEquals("On Main")
        }
    }
}
