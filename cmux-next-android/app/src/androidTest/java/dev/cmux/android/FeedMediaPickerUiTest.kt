package dev.cmux.android

import android.app.Activity
import android.content.Intent
import android.graphics.Matrix
import android.view.animation.AnimationUtils
import android.view.animation.Transformation
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.compose.setContent
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.core.app.ActivityOptionsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FeedMediaPickerUiTest {
    @get:Rule val compose = createEmptyComposeRule()

    /** Intercept each native launch at the Activity boundary. The test never enumerates
     * photos or assumes the emulator has a particular vendor's gallery installed. */
    @Test fun firstAndRepeatLaunchSlideUpForSingleAndMultipleSelection() {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val calls = mutableListOf<Boolean>()
        val registry = object : ActivityResultRegistry() {
            @Suppress("DEPRECATION")
            override fun <I, O> onLaunch(
                requestCode: Int,
                contract: ActivityResultContract<I, O>,
                input: I,
                options: ActivityOptionsCompat?,
            ) {
                val bundle = requireNotNull(options?.toBundle())
                val resources = bundle.keySet().mapNotNull { bundle.get(it) as? Int }
                assertTrue(R.anim.feed_photo_enter in resources)
                assertTrue(R.anim.feed_photo_hold in resources)
                calls.add(contract is ActivityResultContracts.PickMultipleVisualMedia)
                dispatchResult(requestCode, Activity.RESULT_CANCELED, null)
            }
        }
        val owner = object : ActivityResultRegistryOwner {
            override val activityResultRegistry = registry
        }
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "feed-artifacts")
        }
        ActivityScenario.launch<MainActivity>(intent).use { activity ->
            activity.onActivity {
                it.setContent {
                    CompositionLocalProvider(LocalActivityResultRegistryOwner provides owner) {
                        Column {
                            for (limit in listOf(1, 10, 12)) {
                                val open = rememberFeedMediaPicker(limit, failure = { fail("Picker failed") }) {
                                    assertTrue(it.isEmpty())
                                }
                                Button(onClick = open) { Text("Pick $limit") }
                            }
                        }
                    }
                }
            }
            for (limit in listOf(1, 10, 12)) {
                repeat(2) {
                    compose.onNodeWithText("Pick $limit").performClick()
                    compose.waitForIdle()
                }
            }
            assertEquals(listOf(false, false, true, true, true, true), calls)
        }
        // Check the actual motion resource attached to the first and subsequent intents.
        val slide = AnimationUtils.loadAnimation(app, R.anim.feed_photo_enter)
        slide.initialize(1080, 1600, 1080, 1600)
        slide.startTime = 0L
        fun top(time: Long): Float {
            val frame = Transformation()
            slide.getTransformation(time, frame)
            val values = FloatArray(9)
            frame.matrix.getValues(values)
            return values[Matrix.MTRANS_Y]
        }
        assertEquals(1600f, top(0L), 1f)
        assertTrue(top(slide.duration / 2) in 1f..1599f)
        assertEquals(0f, top(slide.duration), 1f)
    }
}
