package dev.cmux.android

import android.content.Intent
import android.util.Base64
import android.view.TextureView
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.core.view.allViews
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.flowOf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

@RunWith(AndroidJUnit4::class)
class StreamVideoDeviceTest {
    @Test fun oneIdlePageFrameReachesTheSurface() = verifyFrame(keepOpen = true)

    @Test fun lastFrameOfFiniteStreamReachesTheSurface() = verifyFrame(keepOpen = false)

    private fun verifyFrame(keepOpen: Boolean) {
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
            val live = Channel<ByteArray>(1)
            val frames = if (keepOpen) {
                check(live.trySend(accessUnit).isSuccess)
                live.receiveAsFlow()
            } else flowOf(accessUnit)
            val dropped = AtomicBoolean()
            scenario.onActivity { activity ->
                activity.setContent {
                    StreamVideo(
                        frames,
                        Modifier.fillMaxSize(),
                        onFrame = { w, h -> output.offer(w to h) },
                        onError = { output.offer(-1 to -1) },
                        onDrop = { dropped.set(true) },
                        onDecode = { timing.offer(it) },
                    )
                }
            }
            val result = output.poll(15, TimeUnit.SECONDS)
            if (result == null) {
                scenario.onActivity { activity ->
                    val view = activity.window.decorView.allViews.filterIsInstance<TextureView>().firstOrNull()
                    assertNotNull("No stream view attached", view)
                    assertTrue("No GPU-backed rendering", view!!.isHardwareAccelerated)
                    assertTrue("No surface available", view.isAvailable)
                }
                assertTrue("The only frame was dropped", !dropped.get())
            }
            assertNotNull("No output callback", result)
            assertNotEquals("Decoder reported an error", -1 to -1, result)
            assertEquals(160 to 96, result)
            assertTrue((timing.poll(5, TimeUnit.SECONDS) ?: -1) >= 0)
            if (keepOpen) {
                // A drain must not close the incoming stream or leave its codec unusable.
                check(live.trySend(accessUnit).isSuccess)
                assertEquals(160 to 96, output.poll(15, TimeUnit.SECONDS))
                assertTrue((timing.poll(5, TimeUnit.SECONDS) ?: -1) >= 0)
                assertTrue("A fresh keyframe was dropped", !dropped.get())
            }
            live.close()
        }
    }
}
