package dev.cmux.android

import android.app.Activity
import android.app.Instrumentation
import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ChiefHomeDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val to get() = ui.onNodeWithTag("compose.to")
    private val bar get() = ui.onNodeWithTag("compose.bar")
    private val message get() = ui.onNodeWithTag("compose.message")
    private val add get() = ui.onNodeWithContentDescription("Add")
    private val list get() = ui.onNodeWithTag("compose.suggestions")
    private val existing get() = ui.onNodeWithTag("compose.existing")
    private fun SemanticsNodeInteraction.frame() = fetchSemanticsNode().boundsInWindow

    private fun inBothAppearances(block: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = instrumentation.targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val tab = prefs.getString("tab", null)
        try {
            for (look in listOf("light", "dark")) {
                val intent = Intent(app, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                    putExtra("screen", "chief-compose-many")
                    putExtra("appearance", look)
                }
                ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                    ui.waitUntil(10_000) { ui.onAllNodesWithText("Chiefs").fetchSemanticsNodes().isNotEmpty() }
                    block(scenario)
                }
            }
        } finally {
            prefs.edit().putString("tab", tab).apply()
        }
    }

    // Use the real IME inset. Merely checking the Compose tree would miss
    // controls that are composed and visible to accessibility behind the IME.
    private fun docked(scenario: ActivityScenario<MainActivity>, sheet: Boolean = true) {
        val field = if (sheet) message else ui.onNode(hasSetTextAction() and hasAnyAncestor(hasTestTag("compose.existing")))
        ui.waitUntil(10_000) {
            var keyboardTop = 0
            scenario.onActivity { activity ->
                val view = activity.window.decorView
                val insets = ViewCompat.getRootWindowInsets(view)
                val ime = WindowInsetsCompat.Type.ime()
                if (insets != null && insets.isVisible(ime) && insets.getInsets(ime).bottom > 0) {
                    keyboardTop = view.height - insets.getInsets(ime).bottom
                }
            }
            val edge = if (sheet) bar else existing
            keyboardTop > 0 && abs(edge.frame().bottom - keyboardTop) <= 2 &&
                field.frame().bottom <= keyboardTop + 1 && add.frame().bottom <= keyboardTop + 1
        }
        field.assertIsDisplayed()
        add.assertIsDisplayed().assertHasClickAction()
    }

    @Test fun newMessageBarStaysAboveKeyboard() = inBothAppearances { scenario ->
        to.performClick().assertIsFocused()
        docked(scenario)
        to.performTextInput("Chief")
        docked(scenario)
        val first = ui.onNode(hasText("Chief") and hasTestTag("compose.recipient"))
        assertTrue(first.frame().top < bar.frame().top)
        list.performTouchInput { swipeUp() }
        list.performScrollToIndex(7)
        assertTrue(ui.onNodeWithText("Chief 7").frame().bottom <= bar.frame().top + 2)
        docked(scenario)
        message.performClick().performTextInput("hello")
        to.assertTextContains("Chief")
        docked(scenario)

        // Exercise the app's picker launch and cancellation contract without
        // granting the app any personal media or automating the system gallery.
        val requested = AtomicBoolean()
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                val action = intent.action ?: return null
                if (action != Intent.ACTION_OPEN_DOCUMENT && !action.contains("PICK_IMAGES")) return null
                requested.set(true)
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        instrumentation.addMonitor(monitor)
        try {
            add.performClick()
            ui.onNodeWithText("Photos and videos").performClick()
            ui.waitUntil(5_000) { requested.get() }
            message.assertTextContains("hello").performClick()
            docked(scenario)
        } finally {
            instrumentation.removeMonitor(monitor)
        }
        to.performClick().performTextClearance()
        list.performScrollToIndex(0)
        ui.onNodeWithText("Chief").performClick()
        existing.assertIsDisplayed()
        bar.assertDoesNotExist()
        docked(scenario, sheet = false)
        to.performClick().performTextInput("Chief")
        message.assertTextContains("hello")
        docked(scenario)
        message.performClick().performTextClearance()
        message.performTextInput("y")
        message.assertTextContains("y")
        to.performClick().performTextClearance()
        bar.assertDoesNotExist()
        docked(scenario, sheet = false)
        ui.onNode(hasSetTextAction() and hasAnyAncestor(hasTestTag("compose.existing"))).assertTextContains("y")
    }

    /** iOS photo-library-one-tap assertion: one touch dismisses the attach menu
     * and starts the native picker without requiring a second tap. */
    @Test fun photoLibraryOneTapClosesChiefMenuAndStartsPicker() = inBothAppearances { _ ->
        val requested = AtomicBoolean()
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                val action = intent.action ?: return null
                if (!action.contains("PICK_IMAGES") && action != Intent.ACTION_OPEN_DOCUMENT) return null
                requested.set(true)
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        instrumentation.addMonitor(monitor)
        try {
            add.performClick()
            ui.onNodeWithText("Photos and videos").assertIsDisplayed().performTouchInput { click() }
            ui.waitUntil(2_000) { requested.get() }
            ui.onNodeWithText("Photos and videos").assertDoesNotExist()
            ui.onNodeWithTag("compose.bar").assertIsDisplayed()
        } finally {
            instrumentation.removeMonitor(monitor)
        }
    }

    @Test fun newMessageScrollEdges() = inBothAppearances {
        val first = ui.onNodeWithText("Chiefs")
        val rest = first.frame().top
        assertTrue(list.frame().top < to.frame().top)
        assertTrue(list.frame().bottom > add.frame().bottom)
        assertTrue(rest >= to.frame().bottom)
        // The list has a section heading and 31 Chiefs. Inspect the actual
        // row positions underneath the pinned header and composer.
        list.performScrollToIndex(15)
        val middle = ui.onAllNodesWithTag("compose.recipient").fetchSemanticsNodes().map { it.boundsInWindow }
        assertTrue(middle.any { it.top < to.frame().bottom && it.bottom > list.frame().top })
        assertTrue(middle.any { it.bottom > add.frame().top && it.top < list.frame().bottom })
        list.performScrollToIndex(31)
        val last = ui.onAllNodesWithTag("compose.recipient").onLast()
            .assertTextContains("Builder").assertIsDisplayed().frame()
        assertTrue(last.bottom <= bar.frame().top + 2)
        list.performScrollToIndex(0)
        assertEquals(rest, first.frame().top, 2f)
        message.performClick().performTextInput("hi")
        ui.onNodeWithContentDescription("Send").performClick()
        val notice = ui.onNodeWithTag("compose.notice").assertIsDisplayed()
        assertTrue(first.frame().top >= notice.frame().bottom)
        list.performTouchInput { swipeUp() }
        notice.assertIsDisplayed()
        message.assertTextContains("hi")
        list.performScrollToIndex(0)
        ui.onNodeWithText("Chief").performClick()
        existing.assertIsDisplayed()
        bar.assertDoesNotExist()
    }
}
