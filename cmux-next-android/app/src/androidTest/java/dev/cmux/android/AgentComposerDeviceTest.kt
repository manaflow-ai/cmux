package dev.cmux.android

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.compose.setContent
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.core.app.ActivityOptionsCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicInteger

/** Transcript cases use the complete offline workspace. Component cases host the same composer
 * in a small window with a local font scale, without changing the emulator's global settings. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class AgentComposerDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
    private fun part(id: String) = ui.onNodeWithTag("agent.composer.$id")
    private fun transcript() = ui.onNodeWithTag("agent.transcript")
    private fun bounds(id: String) = part(id).assertIsDisplayed().fetchSemanticsNode().boundsInWindow
    private fun lines(n: Int) = (1..n).joinToString("\n") { if (it <= 6) "i" else "MMMMMMMM" }

    private fun launch(scene: String, block: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val previous = prefs.getString("tab", null)
        val dismiss = prefs.takeIf { it.contains("dismissKeyboardAfterSend") }?.getBoolean("dismissKeyboardAfterSend", true)
        val intent = Intent(app, MainActivity::class.java).apply {
            putExtra("screen", scene)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        }
        try {
            prefs.edit().putBoolean("dismissKeyboardAfterSend", true).apply()
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                ui.waitUntil(20_000) {
                    ui.onAllNodesWithTag("agent.composer.card").fetchSemanticsNodes().size == 1
                }
                block(scenario)
            }
        } finally {
            val edit = prefs.edit().putString("tab", previous)
            if (dismiss == null) edit.remove("dismissKeyboardAfterSend") else edit.putBoolean("dismissKeyboardAfterSend", dismiss)
            edit.apply()
        }
    }

    private fun keyboard(scenario: ActivityScenario<MainActivity>, visible: Boolean) {
        if (!visible) scenario.onActivity {
            ViewCompat.getWindowInsetsController(it.window.decorView)?.hide(WindowInsetsCompat.Type.ime())
        }
        var last = -1
        var stable = 0L
        ui.waitUntil(12_000) {
            var bottom = -1
            var windowHeight = 0
            scenario.onActivity {
                val decor = it.window.decorView
                windowHeight = decor.height
                bottom = ViewCompat.getRootWindowInsets(decor)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: -1
            }
            if (bottom != last) stable = SystemClock.uptimeMillis()
            last = bottom
            // Android publishes the destination inset before Compose finishes
            // the animation. The visible dock must reach the keyboard too.
            bottom >= 0 && (bottom > 0) == visible && SystemClock.uptimeMillis() - stable >= 200 &&
                (!visible || kotlin.math.abs(bounds("dock").bottom - (windowHeight - bottom)) <= 2f)
        }
    }

    private fun checkDock() {
        val list = transcript().assertIsDisplayed().fetchSemanticsNode()
        val dock = part("dock").assertIsDisplayed().fetchSemanticsNode()
        val card = part("card").assertIsDisplayed().fetchSemanticsNode()
        // A query synchronizes with Compose and can cross a platform IME frame.
        // Read all three live coordinates in the same main-thread callback.
        ui.runOnIdle {
            val frame = dock.boundsInWindow
            assertEquals("Transcript and dock must share their edge", list.boundsInWindow.bottom, frame.top, 2f)
            assertTrue(card.boundsInWindow.bottom <= frame.bottom)
        }
    }

    @Test fun newestMessageTracksDock() = launch("agent-markdown") { scenario ->
        fun gap(): Float {
            checkDock()
            val last = ui.onNodeWithText("41.0s").assertIsDisplayed().fetchSemanticsNode()
            val card = part("card").assertIsDisplayed().fetchSemanticsNode()
            return ui.runOnIdle { card.boundsInWindow.top - last.boundsInWindow.bottom }
        }
        val pinned = gap()
        assertTrue(pinned > 0)
        part("collapsed").performTouchInput { click() }
        keyboard(scenario, true)
        assertEquals(pinned, gap(), 2f)
        for (n in listOf(1, 3, 6, 9)) {
            part("field").performTextReplacement(lines(n))
            assertEquals("Tail moved away on line $n", pinned, gap(), 2f)
        }
        keyboard(scenario, false)
        assertEquals(pinned, gap(), 2f)
        transcript().performTouchInput {
            // Drag partway through history, then hold before release to avoid a fling to the top.
            down(center)
            for (n in 1..6) moveTo(Offset(center.x, center.y + height * n / 20f), 30L)
            advanceEventTime(180L)
            up()
        }
        ui.onNodeWithContentDescription("Jump to bottom").assertIsDisplayed()
        val scroll = transcript().fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
        val before = scroll.value()
        part("field").performTextReplacement("Short")
        checkDock()
        val after = transcript().fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
        assertEquals("Preserve the reading position during a draft resize", before, after.value(), 2f)
    }

    @Test fun dockDoesNotMutateDraftDuringRelayout() = launch("agent-markdown") { scenario ->
        part("collapsed").performClick()
        keyboard(scenario, true)
        // Cross the suggestions, growth and internal scroll boundaries repeatedly. A layout
        // loop or a nested state write fails the test before the next idle frame.
        repeat(3) {
            for (draft in listOf("a", lines(9), "/", "/cl", lines(3))) {
                part("field").performTextReplacement(draft)
                ui.waitForIdle()
                checkDock()
                part("field").assertTextEquals(draft).assertIsFocused()
                val frame = bounds("card")
                ui.mainClock.advanceTimeByFrame()
                assertEquals(frame, bounds("card"))
            }
        }
    }

    @Test fun multilineFieldGrowsThenScrolls() = launch("agent-markdown") { scenario ->
        part("collapsed").performClick()
        keyboard(scenario, true)
        val frames = (1..12).map { n ->
            part("field").performTextReplacement(lines(n))
            val field = bounds("field")
            val add = bounds("add")
            val send = bounds("primary")
            assertTrue("Controls belong below the draft", field.bottom <= send.top + 1f)
            assertTrue(add.right < bounds("model").right && add.right < send.left)
            assertEquals(add.center.y, send.center.y, 2f)
            field
        }
        frames.forEach { assertEquals(frames.first().bottom, it.bottom, 2f) }
        assertTrue(frames[2].top < frames[0].top)
        assertTrue(frames[5].top < frames[2].top)
        assertEquals(frames[5].height, frames.last().height, 2f)
        val end = part("field").captureToImage().toPixelMap()
        part("field").performTouchInput { swipeDown() }
        val start = part("field").captureToImage().toPixelMap()
        assertEquals(end.height, start.height)
        // Lines 7–12 are wide M's, while 1–6 are thin i's. A stationary field which only
        // clips overflow cannot pass this check by changing a blinking cursor.
        var changed = 0
        for (y in 0 until end.height step 2) {
            for (x in end.width / 12 until end.width / 2 step 2) {
                if (end[x, y] != start[x, y]) changed++
            }
        }
        assertTrue("Dragging did not scroll the draft", changed > 100)
        part("field").assertTextEquals(lines(12))
        assertEquals(frames.last().bottom, bounds("field").bottom, 2f)
    }

    @Test fun sendFromHistoryReturnsToBottom() = launch("agent-long") { scenario ->
        part("collapsed").performClick()
        keyboard(scenario, true)
        transcript().performTouchInput { swipeDown() }
        val jump = ui.onNodeWithContentDescription("Jump to bottom")
        jump.assertIsDisplayed()
        part("field").performTextReplacement("Run\nthe\nchecks")
        jump.assertIsDisplayed()
        part("primary").assertIsDisplayed().performTouchInput { click() }
        keyboard(scenario, false)
        ui.onNodeWithText("Run the Rust tests?").assertIsDisplayed()
        ui.onNodeWithText("Run\nthe\nchecks").assertIsDisplayed()
        jump.assertDoesNotExist()
        part("collapsed").assertIsDisplayed()
        checkDock()
    }

    /** Exercise the real dropdown through the native launch boundary without reading a gallery. */
    @Test fun plusMenuRetainsFirstTap() {
        val opens = AtomicInteger()
        val owner = object : ActivityResultRegistryOwner {
            override val activityResultRegistry = object : ActivityResultRegistry() {
                override fun <I, O> onLaunch(
                    requestCode: Int, contract: ActivityResultContract<I, O>, input: I, options: ActivityOptionsCompat?,
                ) {
                    assertTrue(contract is ActivityResultContracts.PickMultipleVisualMedia)
                    opens.incrementAndGet()
                    dispatchResult(requestCode, Activity.RESULT_CANCELED, null)
                }
            }
        }
        for (dark in listOf(false, true)) {
            val changing = mutableIntStateOf(0)
            host(dark, owner = owner, generation = changing) {
                repeat(2) {
                    val before = opens.get()
                    part("add").performTouchInput { click() }
                    val photos = ui.onNodeWithText("Photos")
                    photos.assertIsDisplayed()
                    repeat(3) { ui.runOnIdle { changing.intValue++ } }
                    photos.assertIsDisplayed().performTouchInput { click() }
                    ui.waitUntil(5_000) { opens.get() > before }
                    photos.assertDoesNotExist()
                    assertEquals(before + 1, opens.get())
                }
            }
        }
    }

    @Test fun tallDraftKeepsSameBorderAndFill() {
        for (dark in listOf(false, true)) host(dark) {
            fun rim(): List<Int> {
                // On a loaded emulator PixelCopy can miss its callback deadline even
                // after Compose is idle. Retry that timeout once on a new frame.
                val card = part("card").assertIsDisplayed()
                val pixels = try {
                    card.captureToImage()
                } catch (failure: AssertionError) {
                    if (failure.message != "Failed waiting for PixelCopy!") throw failure
                    ui.mainClock.advanceTimeByFrame()
                    card.assertIsDisplayed().captureToImage()
                }.toPixelMap()
                // Sample the straight edges and inset fill, away from text, icons and corners.
                return buildList {
                    for (x in pixels.width / 3..pixels.width * 2 / 3 step 8) {
                        for (y in 0..8) {
                            add(pixels[x, y].toArgb())
                            add(pixels[x, pixels.height - y - 1].toArgb())
                        }
                    }
                }
            }
            part("field").performTextReplacement("i")
            val initial = rim()
            assertTrue("Missing glass rim", initial.distinct().size > 1)
            for (n in listOf(3, 6, 12)) {
                part("field").performTextReplacement(lines(n))
                assertEquals("Card fill changed for $n lines", initial, rim())
            }
            part("field").performTouchInput { swipeDown() }
            assertEquals(initial, rim())
        }
    }

    @Test fun largeTextSlashIsSelectable() {
        // A large advertised command catalogue exercises lazy layout and offscreen reach.
        val available = (1..120).associate { "tool-$it" to "Run tool $it" } + demoCommands
        for (dark in listOf(false, true)) host(dark, scale = 2f, commands = available) {
            part("field").performClick()
            val start = SystemClock.uptimeMillis()
            part("field").performTextInput("/")
            val commands = part("commands").assertIsDisplayed()
            // The IME can advance between separate semantics queries. Sample both
            // live positions in one frame and wait for the dock to stop moving.
            val menu = commands.fetchSemanticsNode()
            val card = part("card").assertIsDisplayed().fetchSemanticsNode()
            var edges = ui.runOnIdle { menu.boundsInWindow.bottom to card.boundsInWindow.top }
            var stableSince = SystemClock.uptimeMillis()
            ui.waitUntil(10_000) {
                val current = ui.runOnIdle { menu.boundsInWindow.bottom to card.boundsInWindow.top }
                if (current != edges) stableSince = SystemClock.uptimeMillis()
                edges = current
                SystemClock.uptimeMillis() - stableSince >= 200
            }
            assertTrue(edges.first <= edges.second)
            assertTrue("Slash stalled", SystemClock.uptimeMillis() - start < 10_000)
            commands.performScrollToIndex(available.size - 1)
            ui.onNodeWithText("/clear").assertIsDisplayed()
            part("field").performTextInput("cl")
            part("field").assertTextEquals("/cl")
            ui.onNodeWithText("/compact").assertDoesNotExist()
            ui.onNodeWithText("/clear").assertIsDisplayed().performClick()
            part("field").assertTextEquals("/clear ").assertIsFocused()
            commands.assertDoesNotExist()
            part("primary").assertIsDisplayed()
        }
    }

    private fun host(
        dark: Boolean,
        scale: Float = 1f,
        owner: ActivityResultRegistryOwner? = null,
        commands: Map<String, String> = demoCommands,
        generation: MutableIntState = mutableIntStateOf(0),
        block: () -> Unit,
    ) = launch("agent-new") { scenario ->
        scenario.onActivity { activity ->
            activity.setContent {
                val density = LocalDensity.current
                val scheme = if (dark) darkColorScheme() else lightColorScheme()
                CompositionLocalProvider(
                    LocalActivityResultRegistryOwner provides (owner ?: activity),
                    LocalPrefs provides prefs,
                    LocalDemo provides true,
                    LocalDensity provides Density(density.density, scale),
                ) {
                    MaterialTheme(colorScheme = scheme) {
                        Surface(Modifier.fillMaxSize()) {
                            Box(
                                Modifier.safeDrawingPadding().imePadding().fillMaxSize(),
                                contentAlignment = Alignment.BottomCenter,
                            ) {
                                Box(Modifier.widthIn(max = 320.dp).heightIn(max = 360.dp)) {
                                    var draft by remember { mutableStateOf("") }
                                    AgentComposer(
                                        title = "", draft = draft, edit = { draft = it },
                                        busy = generation.intValue % 2 != 0, attachments = emptyList(),
                                        attach = {}, remove = {}, send = {}, stop = {},
                                        options = {}, voice = false, setVoice = {},
                                        model = "Model ${generation.intValue}", commands = commands,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        ui.waitForIdle()
        block()
    }
}
