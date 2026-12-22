package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.SdkSuppress
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Time a genuine kept-tab open through the frame submitted with the transcript
 * visible. A callback registered for the old tab cannot finish this sample. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
@SdkSuppress(minSdkVersion = 29)
class ChiefBenchDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun openResponseEndsAfterTheFrameContainingTheKeptTranscript() {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "chief")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { activity ->
                val field = compose.onNodeWithTag("chief.composer", useUnmergedTree = true)
                field.performClick().performTextInput("Kept draft")
                // Chief leaves the phone tabs unplaced while the keyboard covers them.
                // Finish dismissing it before switching tabs or starting the sample.
                val ime = WindowInsetsCompat.Type.ime()
                fun keyboardVisible(): Boolean {
                    var visible = false
                    activity.onActivity {
                        visible = ViewCompat.getRootWindowInsets(it.window.decorView)?.isVisible(ime) == true
                    }
                    return visible
                }
                compose.waitUntil(10_000) { keyboardVisible() }
                activity.onActivity { ViewCompat.getWindowInsetsController(it.window.decorView)?.hide(ime) }
                val settings = compose.onNodeWithTag("shell.tab.settings")
                compose.waitUntil(10_000) { !keyboardVisible() && settings.isDisplayed() }
                settings.performClick().assertIsSelected()
                field.assertDoesNotExist()
                val committedAt = AtomicLong()
                val complete = CountDownLatch(1)
                val start = SystemClock.elapsedRealtimeNanos()
                compose.onNodeWithTag("shell.tab.chief").performClick()
                field.assertTextContains("Kept draft")
                compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
                val observed = SystemClock.elapsedRealtimeNanos()
                activity.onActivity { current ->
                    val root = current.window.decorView
                    assertTrue(root.isHardwareAccelerated)
                    root.viewTreeObserver.registerFrameCommitCallback {
                        committedAt.set(SystemClock.elapsedRealtimeNanos())
                        complete.countDown()
                    }
                    root.postInvalidateOnAnimation()
                }
                assertTrue("Waiting for the kept transcript frame", complete.await(5L, TimeUnit.SECONDS))
                assertTrue(committedAt.get() >= observed && observed >= start)
                field.assertTextContains("Kept draft")
                compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
            }
        } finally {
            prefs.edit().putString("tab", oldTab).apply()
        }
    }
}
