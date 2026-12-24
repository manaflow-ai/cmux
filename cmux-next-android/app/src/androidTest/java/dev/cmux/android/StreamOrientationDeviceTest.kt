package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Android handles the iOS portrait-request refusal by leaving orientation to the system.
 * Exercise both layouts inside the existing Activity without rotating a device or its display. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class StreamOrientationDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun scene(block: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            .putExtra("screen", "welcome")
        ActivityScenario.launch<MainActivity>(intent).use(block)
    }

    @Test fun closingLandscapeViewerLeavesSystemOrientationUntouched() = scene { scenario ->
        val open = mutableStateOf(true)
        val portrait = mutableStateOf(true)
        var before = 0
        scenario.onActivity { activity ->
            before = activity.requestedOrientation
            val prefs = activity.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
            activity.setContent {
                MaterialTheme {
                    CompositionLocalProvider(LocalDemo provides true, LocalPrefs provides prefs) {
                        val size = if (portrait.value) Modifier.size(270.dp, 360.dp) else Modifier.size(330.dp, 210.dp)
                        Box(size) {
                            if (open.value) DesktopViewer("screen-sharing", { open.value = false })
                            else Text("Closed")
                        }
                    }
                }
            }
        }
        compose.onNodeWithContentDescription("Demo desktop").assertIsDisplayed()
        compose.runOnIdle { portrait.value = false }
        compose.onNodeWithContentDescription("Demo desktop").assertIsDisplayed()
        compose.onNodeWithContentDescription("Close screen sharing").performClick()
        compose.onNodeWithText("Closed").assertIsDisplayed()
        scenario.onActivity { assertEquals(before, it.requestedOrientation) }
    }

    @Test fun computerCardIsAnImageWithNoInputControls() = scene { scenario ->
        scenario.onActivity { activity ->
            activity.setContent {
                CompositionLocalProvider(LocalDemo provides true) {
                    Box(Modifier.size(320.dp, 200.dp)) { StreamCloudDesktopPreview("Build box") }
                }
            }
        }
        compose.onNodeWithContentDescription("Build box desktop, view only")
            .assertIsDisplayed().assertHasNoClickAction()
        compose.onNodeWithContentDescription("Keyboard").assertDoesNotExist()
        compose.onNodeWithContentDescription("Trackpad").assertDoesNotExist()
        compose.onAllNodes(hasSetTextAction()).assertCountEquals(0)
    }
}
