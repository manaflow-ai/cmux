package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.view.TextureView
import androidx.activity.compose.setContent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.allViews
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class StreamSimulatorDemoDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, test: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        try {
            val intent = Intent(app, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                .putExtra("screen", scene)
            ActivityScenario.launch<MainActivity>(intent).use(test)
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }

    @Test fun simulatorDemoProducesChangingPicturesBehindTheControls() = launch("simulator") { scenario ->
        ui.waitUntilAtLeastOneExists(hasTestTag("browser.meter"), 15_000)
        ui.onNodeWithTag("browser.meter").assertTextContains("390×760", substring = true)
        ui.onNodeWithTag("simulator.screen").assertIsDisplayed()
        // Read only the TextureView. A moving diagnostic clock cannot satisfy this check.
        fun sample(): Int? {
            var value: Int? = null
            scenario.onActivity { activity ->
                val view = activity.window.decorView.allViews.filterIsInstance<TextureView>()
                    .firstOrNull { it.isShown && it.isAvailable } ?: return@onActivity
                val bitmap = view.getBitmap(78, 152) ?: return@onActivity
                val pixel = bitmap.getPixel(39, 76)
                bitmap.recycle()
                if (Color.alpha(pixel) > 0 && pixel != Color.BLACK && pixel != Color.WHITE) value = pixel
            }
            return value
        }
        var first: Int? = null
        ui.waitUntil(5_000) {
            val current = sample() ?: return@waitUntil false
            if (first == null) first = current
            current != first
        }
        ui.onNodeWithTag("simulator.keyboard").performClick()
        ui.onNodeWithTag("simulator.keyboard").assertContentDescriptionEquals("Hide Keyboard").performClick()
        ui.onNodeWithTag("simulator.keyboard").assertContentDescriptionEquals("Keyboard")
    }

    @Test fun theLoadingSceneNeverStartsPlayback() = launch("simulator-loading") {
        ui.waitUntilAtLeastOneExists(hasText("Opening the simulator on your Mac…"), 15_000)
        ui.onNodeWithTag("simulator.screen").assertDoesNotExist()
        ui.onNodeWithTag("browser.meter").assertDoesNotExist()
    }

    @Test fun demoSendsTouchesAndButtonsThroughTheSameInputAdapter() = launch("welcome") { scenario ->
        val events = mutableListOf<Pair<String, Boolean>>()
        scenario.onActivity { activity ->
            activity.setContent {
                StreamSimulatorDemo { packet, reliable ->
                    val name = when (packet.getString("e")) {
                        "button" -> packet.getString("button")
                        "pointer" -> {
                            assertTrue(packet.getDouble("x") in 0.0..1.0 && packet.getDouble("y") in 0.0..1.0)
                            packet.getString("kind")
                        }
                        else -> error("Unexpected event")
                    }
                    events.add(name to reliable)
                }
            }
        }
        ui.waitUntilAtLeastOneExists(hasTestTag("simulator.screen"), 15_000)
        val surface = ui.onNodeWithTag("simulator.screen")
        surface.performTouchInput { click(center) }
        ui.onNodeWithTag("simulator.home").performClick()
        ui.onNodeWithTag("simulator.lock").performClick()
        ui.runOnIdle {
            assertEquals(listOf("down" to true, "up" to true, "home" to true, "lock" to true), events)
            events.clear()
        }
        surface.performTouchInput { swipe(center, center.copy(y = center.y / 2), 400L) }
        ui.runOnIdle {
            assertEquals("down" to true, events.first())
            assertTrue(("move" to false) in events)
            assertEquals("up" to true, events.last())
        }
    }
}
