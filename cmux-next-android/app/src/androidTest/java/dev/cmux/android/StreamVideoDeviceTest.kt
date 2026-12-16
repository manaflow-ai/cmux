package dev.cmux.android

import android.content.Intent
import android.util.Base64
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.flow.flowOf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class StreamVideoDeviceTest {
    @Test fun oneIdlePageFrameReachesTheSurface() {
        // One red frame from ffmpeg lavfi color=red:size=160x96, x264 baseline,
        // zerolatency, no SEI. There is no second frame to wake up a blocked drain.
        val accessUnit = Base64.decode(
            "AAAAAWdCwAvZAo2wEQAAAwABAAADADKPFCpIAAAAAWjLg8sgAAABZYiEBLxGKAAKi8cAASjY4AAvrScnJycnJycnJ111111111111111111111111111111111111111111111111114",
            Base64.DEFAULT,
        )
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            .putExtra("screen", "welcome")
        ActivityScenario.launch<MainActivity>(intent).use { scenario ->
            val output = ArrayBlockingQueue<Pair<Int, Int>>(1)
            val timing = ArrayBlockingQueue<Int>(1)
            val frames = flowOf(accessUnit)
            scenario.onActivity { activity ->
                activity.setContent {
                    StreamVideo(
                        frames,
                        Modifier.fillMaxSize(),
                        onFrame = { w, h -> output.offer(w to h) },
                        onError = { output.offer(-1 to -1) },
                        onDrop = {},
                        onDecode = { timing.offer(it) },
                    )
                }
            }
            assertEquals(160 to 96, output.poll(15, TimeUnit.SECONDS))
            assertTrue((timing.poll(5, TimeUnit.SECONDS) ?: -1) >= 0)
        }
    }
}
