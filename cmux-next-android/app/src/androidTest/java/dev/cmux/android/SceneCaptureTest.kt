package dev.cmux.android

import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Bundle
import android.os.Build
import android.os.FileObserver
import android.os.SystemClock
import android.provider.Settings
import android.view.Choreographer
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Opt in through scripts/capture-scenes.py on a dedicated emulator with the debug APK. */
@RunWith(AndroidJUnit4::class)
class SceneCaptureTest {
    private val runner get() = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext

    @Test fun captureDemoScenes() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.containsKey("captureId"))
        check(BuildConfig.DEBUG)
        val id = requireNotNull(args.getString("captureId"))
        require(id.matches(Regex("capture-[a-f0-9]{16}")))
        val destination = File(app.filesDir, id)
        check(destination.mkdir())
        val theme = requireNotNull(args.getString("theme"))
        require(theme == "dark" || theme == "light")
        val scenes = requireNotNull(args.getString("scenes")).split('+')
        require(scenes.isNotEmpty() && scenes.all { demoScene(BuildConfig.DEBUG, it) == it })
        val variant = requireNotNull(args.getString("variant"))
        fun intent(scene: String) = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        ActivityScenario.launch<MainActivity>(intent(scenes.first())).use { scenario ->
            val recording = args.getString("record") == "true"
            fun collect(timing: StringBuilder? = null) {
                scenes.forEachIndexed { index, scene ->
                    if (index > 0 || recording) {
                        scenario.onActivity { activity ->
                            val input = intent(scene)
                            activity.intent = input
                            runner.callActivityOnNewIntent(activity, input)
                        }
                    }
                    timing?.appendLine("$scene ${SystemClock.elapsedRealtime()}")
                    val png = File(destination, "$scene.png")
                    val temp = File(destination, "$scene.pending")
                    val frame = capture(scenario, scene, variant)
                    try {
                        temp.outputStream().buffered().use {
                            check(frame.compress(Bitmap.CompressFormat.PNG, 100, it))
                        }
                        check(temp.renameTo(png))
                    } finally {
                        frame.recycle()
                    }
                }
            }
            if (recording) {
                // Verify the first real frame before the recorder can see the display.
                // Replay this route so its entrance animation is in the clip.
                capture(scenario, scenes.first(), variant).recycle()
                record(destination) {
                    collect(it)
                    // Flush the last submitted image after PNG encoding. screenrecord
                    // emits changes, so a long static tail can otherwise be lost.
                    awaitCommit(scenario)
                }
            } else {
                collect()
            }
        }
    }

    private fun record(directory: File, collect: (StringBuilder) -> Unit) {
        val automation = runner.uiAutomation
        val ime = Settings.Secure.getString(app.contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD)
            ?.substringBefore('/')
        val interrupted = AtomicBoolean()
        val timing = StringBuilder()
        automation.setOnAccessibilityEventListener { event ->
            val owner = event.packageName?.toString()
            if (event.eventType == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED ||
                (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                    owner != null && owner != app.packageName && owner != ime)
            ) interrupted.set(true)
        }
        try {
            check(automation.rootInActiveWindow?.packageName == app.packageName)
            signalRecorder(directory, "start")
            try {
                timing.appendLine("start ${SystemClock.elapsedRealtime()}")
                waitForFrame(500)
                collect(timing)
                waitForFrame(350)
                timing.appendLine("stop ${SystemClock.elapsedRealtime()}")
            } finally {
                // Do not allow ActivityScenario to exit while the display is still recorded.
                signalRecorder(directory, "stop")
            }
            check(!interrupted.get() && automation.rootInActiveWindow?.packageName == app.packageName) {
                "Unexpected window during recording"
            }
            File(directory, "timeline").writeText(timing.toString())
        } finally {
            automation.setOnAccessibilityEventListener(null)
            if (interrupted.get()) {
                // A heads-up notification can leave the activity active. Discard
                // the affected batch, including screenshots and its timeline.
                directory.listFiles()?.filter { it.extension == "png" || it.name == "timeline" }
                    ?.forEach { it.delete() }
            }
        }
    }

    @Suppress("DEPRECATION") // The File overload needs API 29.
    private fun signalRecorder(directory: File, action: String) {
        val ack = CountDownLatch(1)
        val observer = object : FileObserver(directory.path, FileObserver.CREATE) {
            override fun onEvent(event: Int, path: String?) {
                if (path == action) ack.countDown()
            }
        }
        observer.startWatching()
        try {
            runner.sendStatus(2, Bundle().apply { putString("capture", "${directory.name}-$action") })
            check(ack.await(30, TimeUnit.SECONDS)) { "Recorder did not acknowledge $action" }
        } finally {
            observer.stopWatching()
        }
    }

    private fun capture(
        scenario: ActivityScenario<MainActivity>,
        scene: String,
        variant: String,
    ): Bitmap {
        val automation = runner.uiAutomation
        val wantsIme = scene.startsWith("email") || scene.startsWith("search") ||
            scene in setOf("chief-keyboard", "chief-typing", "chief-turn-failed", "feed-reply", "agent-find",
                "browser-address", "browser-find", "terminal-find")
        // Wait for Compose to consume the new intent before timing animations.
        // A traversal alone does not guarantee the render thread has submitted
        // this window's frame to the compositor.
        awaitCommit(scenario)
        val animationMs = when {
            // The updating status is intentionally silent for the first ten seconds.
            scene == "agent-list-refreshing" -> 10_500L
            scene.startsWith("welcome") -> 2600L
            scene == "setup" || scene.startsWith("setup-") -> 1150L
            scene.startsWith("terminal") || scene.startsWith("browser") -> 1000L
            wantsIme -> 750L
            else -> 450L
        }
        val requiresTerminal = scene == "terminal" || scene.startsWith("terminal-theme-") ||
            scene in setOf("terminal-long", "terminal-vim", "terminal-alt", "terminal-claude",
                "terminal-claude-stream", "terminal-links", "terminal-streaming")
        val expectedLabel = when (scene) {
            "workspaces" -> "2 need you" // The list plan returns asynchronously from shared Rust.
            "settings" -> "Search Settings"
            "appearance" -> "Appearance"
            "pair" -> "Connect your Mac"
            "search" -> "Search workspaces"
            "welcome" -> "Continue with email"
            else -> null
        }
        repeat(if (requiresTerminal) 48 else 16) { attempt ->
            waitForFrame(if (attempt == 0) animationMs else 250L)
            var ready = false
            scenario.onActivity { activity ->
                val view = activity.window.decorView
                val config = activity.resources.configuration
                val ime = WindowInsetsCompat.Type.ime()
                if (!wantsIme && ViewCompat.getRootWindowInsets(view)?.isVisible(ime) == true) {
                    ViewCompat.getWindowInsetsController(view)?.hide(ime)
                } else {
                    ready = view.isShown && view.width > 0 && when (variant) {
                        "compact" -> config.screenWidthDp in 1..360
                        "wide" -> config.screenWidthDp >= 600
                        "landscape" -> config.orientation == Configuration.ORIENTATION_LANDSCAPE
                        "large-text" -> config.fontScale >= 1.45f
                        else -> true
                    }
                }
            }
            val root = automation.rootInActiveWindow
            if (!ready || root == null || root.packageName != app.packageName) return@repeat
            if (expectedLabel != null && !root.hasLabel(expectedLabel)) return@repeat
            if (requiresTerminal && !root.hasTerminalKeyboard()) return@repeat
            if ((scene == "setup" || scene.startsWith("setup-")) &&
                !root.hasLabel("Continue") && !root.hasLabel("Skip")) return@repeat
            if (scene == "agent-list-refreshing" && !root.hasUpdatingStatus()) return@repeat
            val raw = automation.takeScreenshot() ?: return@repeat
            val image = if (raw.config == Bitmap.Config.HARDWARE) {
                raw.copy(Bitmap.Config.ARGB_8888, false).also { raw.recycle() } ?: return@repeat
            } else raw
            if (automation.rootInActiveWindow?.packageName == app.packageName && hasContent(image, requiresTerminal)) {
                return image
            }
            image.recycle()
        }
        error("No visible app frame for $scene ($variant)")
    }

    private fun awaitCommit(scenario: ActivityScenario<MainActivity>) {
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

    private fun AccessibilityNodeInfo.hasLabel(label: String): Boolean {
        if (isVisibleToUser && (text?.contains(label) == true || contentDescription?.contains(label) == true)) return true
        return (0 until childCount).any { getChild(it)?.hasLabel(label) == true }
    }

    // Compose provides virtual accessibility nodes. Text search on the host
    // Android view can skip these, so inspect the visible semantics directly.
    // On a cold WebView a single frame can still show the transient connecting overlay.
    private fun AccessibilityNodeInfo.hasTerminalKeyboard(): Boolean {
        if (isVisibleToUser && isEnabled && contentDescription == "Keyboard") return true
        return (0 until childCount).any { getChild(it)?.hasTerminalKeyboard() == true }
    }

    private fun AccessibilityNodeInfo.hasUpdatingStatus(): Boolean {
        if (isVisibleToUser && text?.contains("Updating…") == true) return true
        return (0 until childCount).any { getChild(it)?.hasUpdatingStatus() == true }
    }

    private fun waitForFrame(delayMs: Long) {
        val frame = CountDownLatch(1)
        runner.runOnMainSync {
            val clock = Choreographer.getInstance()
            clock.postFrameCallbackDelayed({
                clock.postFrameCallback { frame.countDown() }
            }, delayMs)
        }
        check(frame.await(30, TimeUnit.SECONDS)) { "Frame timed out" }
    }

    // Exclude system bars when checking for blank or FLAG_SECURE frames.
    private fun hasContent(image: Bitmap, terminal: Boolean): Boolean {
        val left = image.width / 16
        // An enabled terminal toolbar can precede the WebView's rendered
        // glyphs. Check inside the grid so a blank first paint never qualifies.
        val top = if (terminal) image.height / 4 else image.height / 10
        val base = image.getPixel(left, top)
        var contrast = 0
        for (y in top until image.height - top step 4) {
            for (x in left until image.width - left step 4) {
                val pixel = image.getPixel(x, y)
                if (kotlin.math.abs(Color.red(pixel) - Color.red(base)) > 30 ||
                    kotlin.math.abs(Color.green(pixel) - Color.green(base)) > 30 ||
                    kotlin.math.abs(Color.blue(pixel) - Color.blue(base)) > 30
                ) {
                    if (++contrast >= (if (terminal) 40 else 8)) return true
                }
            }
        }
        return false
    }
}
