package dev.cmux.android

import android.os.Build
import androidx.test.core.app.ActivityScenario
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Compose can be idle while PixelCopy still sees the window's preceding size. */
internal fun awaitCommit(scenario: ActivityScenario<MainActivity>) {
    val commit = CountDownLatch(1)
    scenario.onActivity { activity ->
        val view = activity.window.decorView
        if (Build.VERSION.SDK_INT >= 29 && view.isHardwareAccelerated) {
            view.viewTreeObserver.registerFrameCommitCallback { commit.countDown() }
            view.invalidate()
        } else {
            view.postOnAnimation { view.postOnAnimation { commit.countDown() } }
        }
    }
    check(commit.await(30, TimeUnit.SECONDS)) { "App frame was not submitted" }
}
