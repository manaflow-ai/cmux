package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Bundle
import android.os.FileObserver
import android.os.SystemClock
import android.provider.Settings
import android.view.Choreographer
import android.webkit.WebView
import androidx.core.view.allViews
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeLeft
import androidx.compose.ui.test.swipeRight
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.performTextReplacement
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.Closeable
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Opt in through scripts/capture-scenes.py on a dedicated emulator with the debug APK. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class SceneCaptureTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val runner get() = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext

    private val declaredRoutes by lazy {
        val names = app.assets.open("scenes.json").bufferedReader().use { org.json.JSONArray(it.readText()) }
        (0 until names.length()).mapTo(mutableSetOf()) { names.getString(it) }
    }

    private fun requireRoute(name: String) {
        require(demoScene(BuildConfig.DEBUG, name) == name && name in declaredRoutes) { "Unregistered demo route" }
        require(isOnboarding(name) || name == "loading" || name == "sidebar" ||
            name.substringBefore('-') == "chief" || RootTab.forRoute(name, feed = true) != RootTab.CHIEF
        ) { "Unknown route falls back to Chief" }
    }

    // The iOS comparison run explicitly selects its theme and enables Feed.
    // Use the same demo settings so the selected swatch and tab bar match.
    private fun SharedPreferences.resetDemoFixture(theme: String) {
        edit().clear().putString("activeTeam", "demo").putString("tab", "chief")
            .putString("appearance", theme).putBoolean("feed", true).apply()
    }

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
        require(scenes.isNotEmpty())
        scenes.forEach(::requireRoute)
        val variant = requireNotNull(args.getString("variant"))
        val demoPrefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousDemo = demoPrefs.all
        demoPrefs.resetDemoFixture(theme)
        try {
          fun intent(scene: String) = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        ActivityScenario.launch<MainActivity>(intent(scenes.first())).use { scenario ->
            val recording = args.getString("record") == "true"
            fun collect(timing: StringBuilder? = null) {
                // Overlap one encode with the next scene's composition and settling.
                // Video timing includes the original synchronous PNG write.
                FrameWriter(destination, parallel = !recording).use { writer ->
                    scenes.forEachIndexed { index, scene ->
                        if (index > 0 || recording) {
                            scenario.onActivity { activity ->
                                // Reset on the activity thread so the onNewIntent root
                                // cannot observe preferences from the preceding scene.
                                demoPrefs.resetDemoFixture(theme)
                                val input = intent(scene)
                                activity.intent = input
                                runner.callActivityOnNewIntent(activity, input)
                            }
                        }
                        timing?.appendLine("$scene ${SystemClock.elapsedRealtime()}")
                        val frame = capture(scenario, scene, variant, writer::drain)
                        writer.save(scene, frame)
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
        } finally {
            val restore = demoPrefs.edit().clear()
            previousDemo.forEach { (key, value) ->
                when (value) {
                    is String -> restore.putString(key, value)
                    is Boolean -> restore.putBoolean(key, value)
                    is Int -> restore.putInt(key, value)
                    is Long -> restore.putLong(key, value)
                    is Float -> restore.putFloat(key, value)
                    is Set<*> -> restore.putStringSet(key, value.filterIsInstance<String>().toSet())
                }
            }
            restore.apply()
        }
    }


    @Test fun captureInteraction() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.containsKey("interactionId"))
        check(BuildConfig.DEBUG)
        val id = requireNotNull(args.getString("captureId"))
        val key = requireNotNull(args.getString("interactionId"))
        val route = requireNotNull(args.getString("screen"))
        val variant = requireNotNull(args.getString("variant"))
        requireRoute(route)
        val theme = requireNotNull(args.getString("theme"))
        require(id.matches(Regex("capture-[a-f0-9]{16}")))
        require(key.matches(Regex("[a-z][a-z0-9-]{0,65}")))
        require(theme == "dark" || theme == "light")
        val destination = File(app.filesDir, id)
        check(destination.mkdir())
        val demoPrefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousDemo = demoPrefs.all
        demoPrefs.resetDemoFixture(theme)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", route).putExtra("appearance", theme)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                compose.waitForIdle()
                compose.onNodeWithTag("demo.entry.$route", useUnmergedTree = true).assertExists()
                val steps = args.getString("steps")
                fun perform() {
                    if (steps != null) performSteps(steps)
                    else performInteraction(requireNotNull(args.getString("action")))
                    compose.waitForIdle()
                }
                fun save(frame: Bitmap) {
                    try {
                        val pending = File(destination, "$key.pending")
                        pending.outputStream().buffered().use { check(frame.compress(Bitmap.CompressFormat.PNG, 100, it)) }
                        check(pending.renameTo(File(destination, "$key.png")))
                    } finally { frame.recycle() }
                }
                if (args.getString("record") == "true") {
                    // Submit the initial scene before the recorder sees an action.
                    awaitCommit(scenario)
                    // Compose can finish a frame while accessibility still reports
                    // the launcher or the previous window. Never record either.
                    compose.waitUntil(10_000) {
                        runner.uiAutomation.rootInActiveWindow?.packageName == app.packageName
                    }
                    record(destination) { timing ->
                        timing.appendLine("$key ${SystemClock.elapsedRealtime()}")
                        perform()
                        save(capture(scenario, route, variant, afterInteraction = true))
                        awaitCommit(scenario)
                    }
                } else {
                    perform()
                    save(capture(scenario, route, variant, afterInteraction = true))
                }
            }
        } finally {
            val restore = demoPrefs.edit().clear()
            previousDemo.forEach { (name, value) ->
                when (value) {
                    is String -> restore.putString(name, value)
                    is Boolean -> restore.putBoolean(name, value)
                    is Int -> restore.putInt(name, value)
                    is Long -> restore.putLong(name, value)
                    is Float -> restore.putFloat(name, value)
                    is Set<*> -> restore.putStringSet(name, value.filterIsInstance<String>().toSet())
                }
            }
            restore.apply()
        }
    }

    /** A toolbar can become enabled before Ghostty paints the first PTY bytes. */
    private fun awaitTerminalPaint(scenario: ActivityScenario<MainActivity>, scene: String) {
        val expression = when {
            scene == "terminal-select" -> {
                compose.waitUntilAtLeastOneExists(hasTestTag("terminal-selection"), 15_000)
                compose.waitUntilAtLeastOneExists(
                    hasTestTag("terminal-message") and androidx.compose.ui.test.hasText("ls -la"), 15_000,
                )
                "holdSelection && !getSelection().isCollapsed && terminalSelection.text().trim().length>0" +
                    " && lines().some(row => row.includes('Finished'))"
            }
            // The first ls or git row may already be in scrollback on a short display.
            scene == "terminal" || scene.startsWith("terminal-theme-") ->
                "Array.from(main.children).some(row => row.textContent.includes('HEAD -> main'))"
            else -> "lines().some(row => row.trim().length > 0)"
        }
        compose.waitUntil(30_000) {
            val done = CountDownLatch(1)
            val painted = AtomicBoolean(false)
            scenario.onActivity { activity ->
                val web = activity.window.decorView.allViews.filterIsInstance<WebView>().firstOrNull { it.isShown }
                if (web == null) done.countDown()
                else web.evaluateJavascript(expression) { result ->
                    if (result != "true") done.countDown()
                    else web.postVisualStateCallback(1L, object : WebView.VisualStateCallback() {
                        override fun onComplete(requestId: Long) {
                            painted.set(true)
                            done.countDown()
                        }
                    })
                }
            }
            done.await(5, TimeUnit.SECONDS) && painted.get()
        }
    }

    private fun performSteps(raw: String) {
        val steps = org.json.JSONArray(java.util.Base64.getDecoder().decode(raw).decodeToString())
        require(steps.length() in 1..20)
        fun nodeText(value: String) = compose.onNodeWithText(value, useUnmergedTree = true)
        fun nodeTag(value: String) = compose.onNodeWithTag(value, useUnmergedTree = true)
        fun tapText(value: String) {
            val node = nodeText(value)
            runCatching { node.performScrollTo() }
            node.performClick()
        }
        fun tapTag(value: String) {
            val node = nodeTag(value)
            runCatching { node.performScrollTo() }
            node.performClick()
        }
        fun input(selector: org.json.JSONObject, value: String) {
            when {
                selector.optString("testTag").isNotEmpty() -> nodeTag(selector.getString("testTag")).performTextInput(value)
                selector.optString("text").isNotEmpty() -> nodeText(selector.getString("text")).performTextInput(value)
                selector.optString("contentDescription").isNotEmpty() -> compose.onNodeWithContentDescription(selector.getString("contentDescription"), useUnmergedTree = true).performTextInput(value)
                selector.optBoolean("hasSetTextAction") -> compose.onNode(hasSetTextAction()).performTextInput(value)
                else -> error("Unsupported input selector")
            }
        }
        for (index in 0 until steps.length()) {
            val step = steps.getJSONObject(index)
            when (step.getString("op")) {
                "tap_text" -> tapText(step.getString("value"))
                "tap_tag" -> tapTag(step.getString("value"))
                "tap_content_description" -> compose.onNodeWithContentDescription(step.getString("value"), useUnmergedTree = true).performClick()
                "swipe_left_tag" -> nodeTag(step.getString("value")).performTouchInput { swipeLeft() }
                "swipe_right_tag" -> nodeTag(step.getString("value")).performTouchInput { swipeRight() }
                "pull_down" -> {
                    val selector = step.optJSONObject("selector")
                    val node = selector?.optString("testTag")?.takeIf { it.isNotEmpty() }?.let(::nodeTag)
                        ?: error("pull_down requires a testTag selector")
                    node.performTouchInput { swipeDown() }
                }
                "replace_text_tag" -> nodeTag(step.getString("value")).performTextReplacement(step.getString("text"))
                "type_tag" -> nodeTag(step.getString("value")).performTextInput(step.getString("text"))
                "input_text" -> input(step.getJSONObject("selector"), step.getString("text"))
                "scroll_to_tag" -> {
                    val value = step.getString("value")
                    runCatching { nodeTag(value).performScrollTo() }.getOrElse {
                        compose.onNodeWithTag("feed.list", useUnmergedTree = true)
                            .performScrollToNode(hasTestTag(value))
                    }
                }
                else -> error("Unknown interaction step ${step.getString("op")}")
            }
            compose.waitForIdle()
        }
    }

    private fun performInteraction(action: String) {
        fun tag(value: String) = compose.onNodeWithTag(value, useUnmergedTree = true)
        fun text(value: String) = compose.onNodeWithText(value, useUnmergedTree = true)
        if (action.startsWith("tabs-")) {
            compose.waitUntilAtLeastOneExists(hasContentDescription("Tab overview"), 15_000)
            compose.onNodeWithContentDescription("Tab overview").performClick()
            compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 15_000)
        }
        if (action in setOf("agent-filter-menu", "agent-search")) {
            compose.waitUntilAtLeastOneExists(hasContentDescription("Search chats"), 15_000)
        } else if (action.startsWith("agent-")) {
            compose.waitUntilAtLeastOneExists(hasTestTag("agent.composer.collapsed"), 15_000)
        }
        when (action) {
            "workspaces-filter-menu" -> compose.onNodeWithContentDescription("Filter").performClick()
            "workspaces-search-transport" -> {
                compose.onNodeWithContentDescription("Filter").performClick()
                text("Search").performClick()
                compose.onNode(hasSetTextAction()).performTextInput("transport")
            }
            "workspaces-row-swipe" -> {
                val row = "workspaces.row/studio/cmux"
                compose.waitUntilAtLeastOneExists(hasTestTag(row), 15_000)
                tag(row).performTouchInput { swipeLeft() }
            }
            "workspaces-new-menu" -> tag("workspaces.new").performClick()
            "tabs-overview" -> Unit
            "tabs-search" -> {
                compose.onNodeWithContentDescription("Search Tabs").performClick()
                compose.onNode(hasSetTextAction()).performTextInput("zsh")
            }
            "tabs-more-menu", "tabs-select-mode" -> {
                tag("workspace.grid.more").performClick()
                if (action == "tabs-select-mode") text("Select Tabs").performClick()
            }
            "agent-slash-suggestions" -> { tag("agent.composer.collapsed").performClick(); tag("agent.composer.field").performTextInput("/") }
            "agent-attachment-menu" -> { tag("agent.composer.collapsed").performClick(); tag("agent.composer.add").performClick() }
            "agent-voice-mode" -> {
                tag("agent.composer.collapsed").performClick()
                tag("agent.composer.add").performClick()
                text("Voice Mode").performScrollTo().performClick()
            }
            "agent-filter-menu" -> compose.onNodeWithContentDescription("Filter").performClick()
            "agent-search" -> compose.onNodeWithContentDescription("Search chats").performTextInput("Refactor")
            "feed-filter-menu" -> compose.onNodeWithContentDescription("Filter").performClick()
            "feed-show-more" -> {
                // The first long entry is initially outside LazyColumn's viewport.
                tag("feed.list").performScrollToNode(hasTestTag("feed.row.0-f-long"))
                compose.waitUntil(10_000) {
                    compose.onAllNodesWithTag("feed.row.showMore", useUnmergedTree = true)
                        .fetchSemanticsNodes().isNotEmpty()
                }
                compose.onAllNodesWithTag("feed.row.showMore", useUnmergedTree = true)[0]
                    .performScrollTo().performClick()
                compose.waitUntilAtLeastOneExists(androidx.compose.ui.test.hasText("Show less"), 10_000)
            }
            "feed-reply-draft" -> tag("feed.reply.field.f-pricing").performTextInput("A review reply")
            "feed-artifacts-menu" -> {
                val more = hasContentDescription("More") and hasAnyAncestor(hasTestTag("agent.standalone.header"))
                compose.waitUntilAtLeastOneExists(more, 15_000)
                compose.onNode(more).performClick()
                compose.waitUntilAtLeastOneExists(androidx.compose.ui.test.hasText("Files and Artifacts"), 10_000)
                text("Files and Artifacts").performClick()
                compose.waitUntilAtLeastOneExists(hasTestTag("artifacts.layout"), 10_000)
            }
            "feed-new-events" -> compose.onNodeWithTag("feed.newPill").performClick()
            else -> error("Unknown interaction $action")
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
                awaitRecorderMarker(directory, "first-frame")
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
    private fun awaitRecorderMarker(directory: File, action: String) {
        val ack = CountDownLatch(1)
        val observer = object : FileObserver(directory.path, FileObserver.CREATE) {
            override fun onEvent(event: Int, path: String?) {
                if (path == action) ack.countDown()
            }
        }
        observer.startWatching()
        try {
            if (File(directory, action).exists()) ack.countDown()
            check(ack.await(30, TimeUnit.SECONDS)) { "Recorder did not produce $action" }
        } finally {
            observer.stopWatching()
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

    // A single writer owns the captured bitmap until publication. The next
    // takeScreenshot waits for it, so a slow encoder cannot build up a queue.
    private class FrameWriter(private val directory: File, parallel: Boolean) : Closeable {
        private val worker = if (parallel) Executors.newSingleThreadExecutor() else null
        private var pending: Future<*>? = null

        fun drain() {
            val prior = pending ?: return
            pending = null
            prior.get()
        }

        fun save(scene: String, frame: Bitmap) {
            fun encode() {
                try {
                    val temp = File(directory, "$scene.pending")
                    temp.outputStream().buffered().use {
                        check(frame.compress(Bitmap.CompressFormat.PNG, 100, it))
                    }
                    check(temp.renameTo(File(directory, "$scene.png")))
                } finally {
                    frame.recycle()
                }
            }
            if (worker == null) return encode()
            try {
                check(pending == null)
                pending = worker.submit(Runnable { encode() })
            } catch (failure: Throwable) {
                frame.recycle()
                throw failure
            }
        }

        override fun close() {
            try {
                drain()
            } finally {
                worker?.shutdown()
            }
        }
    }

    private fun capture(
        scenario: ActivityScenario<MainActivity>,
        scene: String,
        variant: String,
        beforeScreenshot: () -> Unit = {},
        afterInteraction: Boolean = false,
    ): Bitmap {
        val automation = runner.uiAutomation
        val composingRecipient = scene in setOf(
            "chief-compose", "chief-compose-many", "chief-compose-agent", "chief-compose-invalid",
            "chief-compose-picked", "chief-compose-multiple",
        )
        val wantsIme = composingRecipient || scene.startsWith("email") || scene.startsWith("search") ||
            scene in setOf("chief-keyboard", "chief-reply", "chief-typing", "chief-turn-failed", "feed-reply", "agent-find",
                "browser-address", "browser-find", "terminal-find")
        // Wait for Compose to consume the new intent before timing animations.
        // A traversal alone does not guarantee the render thread has submitted
        // this window's frame to the compositor.
        if (!afterInteraction) {
            compose.waitUntil(15_000) {
                compose.onAllNodesWithTag("demo.entry.$scene", useUnmergedTree = true)
                    .fetchSemanticsNodes().size == 1
            }
        }
        if (scene == "agent-list-refreshing" && !afterInteraction) {
            // The delayed status runs on the Compose test clock. Waiting for
            // wall time alone never advances a LaunchedEffect's delay.
            compose.waitUntil(15_000) {
                compose.onAllNodesWithTag("agentChats.search").fetchSemanticsNodes().isNotEmpty()
            }
            compose.mainClock.advanceTimeBy(10_500)
            compose.onNodeWithTag("agentChats.updating").assertIsDisplayed()
        }
        if (scene == "chief-media-multiple" && !afterInteraction) {
            compose.waitUntil(15_000) {
                compose.onAllNodesWithTag("chief.media.thumbnail", useUnmergedTree = true).fetchSemanticsNodes().size == 2
            }
        }
        if (scene == "simulator" && !afterInteraction) {
            // Wait for the codec to render and populate the diagnostic overlay.
            compose.waitUntil(15_000) {
                compose.onAllNodesWithTag("browser.meter", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
            }
        }
        if (!afterInteraction && scene == "feed-permission" && variant == "default") {
            compose.waitUntil(30_000) {
                compose.onAllNodesWithTag("math.display", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() &&
                    compose.onAllNodesWithTag("math.loading", useUnmergedTree = true).fetchSemanticsNodes().isEmpty()
            }
        }
        val animationMs = when {
            scene.startsWith("welcome") -> 2600L
            scene == "finale" -> 1550L
            scene == "setup" || scene.startsWith("setup-") -> 1150L
            scene.startsWith("terminal") || scene.startsWith("browser") -> 1000L
            wantsIme -> 750L
            else -> 450L
        }
        val requiresTerminal = scene == "terminal" || scene.startsWith("terminal-theme-") ||
            scene in setOf("terminal-select", "terminal-long", "terminal-vim", "terminal-alt", "terminal-claude",
                "terminal-claude-stream", "terminal-links", "terminal-streaming")
        if (requiresTerminal && !afterInteraction) {
            // Match the terminal device tests. Accessibility text can be a
            // styled CharSequence or a merged parent with no enabled flag.
            compose.waitUntil(30_000) {
                compose.onAllNodes(hasContentDescription("Keyboard") and isEnabled() and
                    hasAnyAncestor(hasTestTag("terminal-keybar"))).fetchSemanticsNodes().isNotEmpty()
            }
            awaitTerminalPaint(scenario, scene)
        }
        val expectedLabel = if (afterInteraction) null else when (scene) {
            "agent-incoming" -> "Rebasing now"
            "chief" -> "Message Chief"
            "chief-reply" -> "Cancel reply"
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
            // The Compose test clock only advances when the test synchronizes.
            // In particular a WebView callback can enable the terminal keyboard
            // long after the first frame.
            compose.waitForIdle()
            // Wait for the requested root to draw *after* it has composed. A
            // commit from the outgoing scene can otherwise satisfy the latch.
            if (attempt == 0) {
                awaitCommit(scenario)
                waitForFrame(0L)
            }
            beforeScreenshot()
            var ready = false
            scenario.onActivity { activity ->
                val view = activity.window.decorView
                val config = activity.resources.configuration
                val ime = WindowInsetsCompat.Type.ime()
                val visibleIme = ViewCompat.getRootWindowInsets(view)?.isVisible(ime) == true
                val needsKeyboard = !afterInteraction &&
                    (composingRecipient || scene in setOf("chief-turn-failed", "chief-keyboard", "chief-reply", "email"))
                if (needsKeyboard && !visibleIme) return@onActivity
                // Menus, dialogs, searches and drafts may own a second window
                // with its own keyboard. Preserve its actual final state.
                if (!afterInteraction && !wantsIme && visibleIme) {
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

    private fun AccessibilityNodeInfo.hasLabel(label: String): Boolean {
        if (isVisibleToUser && (text?.contains(label) == true || contentDescription?.contains(label) == true)) return true
        return (0 until childCount).any { getChild(it)?.hasLabel(label) == true }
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
        val row = IntArray(image.width)
        var contrast = 0
        for (y in top until image.height - top step 4) {
            // One bitmap read per sampled scanline, preserving the exact sample grid.
            image.getPixels(row, 0, image.width, 0, y, image.width, 1)
            for (x in left until image.width - left step 4) {
                val pixel = row[x]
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
