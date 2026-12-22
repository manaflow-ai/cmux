package dev.cmux.android

import android.app.Activity
import android.app.Instrumentation
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TerminalLinksDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun onlyPublicWebLinksCanProduceBrowserIntents() {
        val target = checkNotNull(terminalLinkTarget("https://cmux.com/docs/ios"))
        val intent = checkNotNull(target.phoneIntent(sheet = true))
        assertEquals(Intent.ACTION_VIEW, intent.action)
        assertTrue(intent.hasCategory(Intent.CATEGORY_BROWSABLE))
        assertEquals(target.value, intent.dataString)
        assertTrue(intent.hasExtra("android.support.customtabs.extra.SESSION"))
        assertFalse(checkNotNull(target.phoneIntent(sheet = false)).hasExtra("android.support.customtabs.extra.SESSION"))
        for (url in listOf("localhost:5173/", "https://server.lan/", "https://app.test/",
            "https://dev.tail123.ts.net/", "https://127.0.0.1/", "file:///Users/me/App.swift")) {
            val local = checkNotNull(terminalLinkTarget(url))
            assertNull(local.phoneIntent(sheet = true))
            assertNull(local.phoneIntent(sheet = false))
        }
    }

    @Test fun tappingAPublicAddressOpensOnceWithoutASelectionMenu() = demo("light") {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        // Block browser launch. This assertion uses the real Android intent
        // dispatch path and never leaves the isolated test activity.
        val requests = ConcurrentLinkedQueue<Intent>()
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                if (intent.action != Intent.ACTION_VIEW) return null
                requests.add(Intent(intent))
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        instrumentation.addMonitor(monitor)
        try {
            tapLink("cmux.com/docs")
            compose.waitUntil(8_000) { requests.isNotEmpty() }
            compose.waitForIdle()
            val request = requests.single()
            assertEquals("https://cmux.com/docs/ios", request.dataString)
            assertTrue(request.hasCategory(Intent.CATEGORY_BROWSABLE))
            assertTrue(request.hasExtra("android.support.customtabs.extra.SESSION"))
            compose.onNodeWithTag("terminal.link").assertDoesNotExist()
            compose.onNodeWithTag("terminal-grid").assertIsDisplayed()
        } finally {
            instrumentation.removeMonitor(monitor)
        }
    }

    @Test fun tappingALocalAddressOpensAnAdjacentWorkspaceTab() = demo("dark") {
        tapLink("localhost")
        waitFor("browser.bottomRow")
        compose.onNodeWithTag("terminal.link").assertDoesNotExist()
    }

    @Test fun selectingAnOsc8LabelOffersItsDestinationWithoutOpeningIt() = demo("dark") {
        point("blog", select = true)
        waitFor("terminal.link.tab")
        compose.onNodeWithText("cmux.com").assertIsDisplayed()
        compose.onNodeWithTag("terminal.link.browser").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithTag("terminal-grid").assertIsDisplayed()
    }

    @Test fun selectingAFragmentOpensTheWholeLinkInAnAdjacentDemoTab() = demo("dark") {
        point("cmux.com", select = true)
        waitFor("terminal.link.tab")
        compose.onNodeWithTag("terminal.link.copy").assertIsDisplayed()
        compose.onNodeWithTag("terminal.link.browser").assertIsDisplayed()
        compose.onNodeWithTag("terminal.link.tab").performClick()
        waitFor("browser.bottomRow")
        compose.onNode(hasText("cmux.com") and hasAnyAncestor(hasTestTag("browser.bottomRow"))).assertIsDisplayed()
    }

    @Test fun longPressSelectsTheWholePrintedHomePathAndOpensTheMacTab() = demo("dark") {
        val at = point("11 home", select = false)
        val cell = checkNotNull(evaluate("measure.getBoundingClientRect().width / 10 / innerWidth")).toFloat()
        val grid = compose.onNodeWithTag("terminal-grid")
        grid.performTouchInput { down(Offset((at.x + 12 * cell) * width, at.y * height)) }
        try {
            compose.waitUntil(7_000) {
                evaluate("holdSelection && terminalSelection.text()==='~/reports/proof.html:12:5'") == "true"
            }
        } finally {
            grid.performTouchInput { up() }
        }
        waitFor("terminal.link.preview")
        compose.onNodeWithText("proof.html").assertIsDisplayed()
        compose.onNodeWithTag("terminal.link.path").assertIsDisplayed()
        compose.onNodeWithTag("terminal.link.browser").assertDoesNotExist()
        compose.onNodeWithTag("terminal.link.preview").performClick()
        waitFor("browser.bottomRow")
    }

    /** Synthetic rows exercise the same linkAt path used by taps and selection gestures. */
    @Test fun linkMetadataMatchesIosFinderVectorsAcrossWrapsAndSelection() = demo("dark") {
        point("cmux.com", select = false)
        fun quote(value: String) = JSONObject.quote(value)
        fun rows(vararg values: String, wraps: Set<Int> = emptySet(), links: String = "[]"): String =
            values.mapIndexed { index, value ->
                "{text:${quote(value)},soft:${quote(value)},wrap:${index in wraps},links:${if (index == 0) links else "[]"}}"
            }.joinToString(",", "[", "]")
        fun link(setup: String, expression: String): String? =
            evaluate("$setup;$expression")?.trim('"')

        assertEquals("https://a.io/x", link(
            "snapshot=${rows("(see https://a.io/x).")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,8)"))
        assertEquals("https://en.wikipedia.org/wiki/Swift_(language)", link(
            "snapshot=${rows("https://en.wikipedia.org/wiki/Swift_(language).")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,8)"))

        assertEquals("https://github.com/manaflow-ai/cmux/pull/1234", link(
            "snapshot=${rows("https://github.com/manaf", "low-ai/cmux/pull/1234", wraps=setOf(1))};cols=24;hyperlinks={destination:()=>null}",
            "linkAt(1,12,16)"))
        assertEquals("https://example.com/a/b?x=1", link(
            "snapshot=${rows("  ⎿ https://example", ".com/a/b?x=1 done")};cols=19;hyperlinks={destination:()=>null}",
            "linkAt(1,3)"))
        assertEquals("null", link(
            "snapshot=${rows("open https://cmux.com now", "and then more text")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(1,1)"))

        assertEquals("http://localhost:5173/", link(
            "snapshot=${rows("listen localhost:5173/")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,9)"))
        assertEquals("/Users/me/cmux/Sources/App.swift", link(
            "snapshot=${rows("error: /Users/me/cmux/Sources/App.swift:120:7")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,10)"))
        assertEquals("null", link(
            "snapshot=${rows("and/or")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,1)"))

        val home = "~/reports/proof.html"
        val near = "snapshot=${rows("near  !", "  $home:12:7")};cols=80;hyperlinks={destination:()=>null}"
        assertEquals(home, link(near, "pressedLink(0,12)?.target"))
        assertEquals("null", link(near, "pressedLink(0,6)"))
        assertEquals("null", link(near, "linkAt(0,12)"))
        assertEquals("[1,2,1,26]", link(near, "(()=>{const l=pressedLink(1,12);return [l.anchor.y,l.anchor.x,l.head.y,l.head.x]})()"))
        assertEquals("~/x.html", link(
            "snapshot=${rows("home ~/x.html")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,7)"))
        assertEquals("null", link(
            "snapshot=${rows("name~/x.html")};cols=80;hyperlinks={destination:()=>null}",
            "linkAt(0,7)"))
        val split = "snapshot=${rows("file ~/reports/", "  proof.html")};cols=20;hyperlinks={destination:()=>null}"
        assertEquals(home, link(split, "pressedLink(1,3)?.target"))
        assertEquals("[0,5,1,11]", link(split, "(()=>{const l=pressedLink(1,3);return [l.anchor.y,l.anchor.x,l.head.y,l.head.x]})()"))

        val oscTarget = "https://cmux.com/blog/terminal-links"
        assertEquals(oscTarget, link(
            "snapshot=${rows("see Click here", links="[[4,14]]")};cols=80;hyperlinks={destination:(label)=>label===\"Click here\"?${quote(oscTarget)}:null}",
            "linkAt(0,5)"))
        assertEquals("https://cmux.com/?ref=term", link(
            "snapshot=${rows("see https://cmux.com here", links="[[4,20]]")};cols=80;hyperlinks={destination:()=>\"https://cmux.com/?ref=term\"}",
            "linkAt(0,8)"))

        // The selection gesture must offer one touched link, preserve OSC 8
        // precedence, reject adjacent links, and reject Select All-sized ranges.
        val one = "https://cmux.com/docs/ios"
        assertEquals(one, link(
            "main.innerHTML='<div>$one</div>';snapshot=${rows(one)};cols=80;hyperlinks={destination:()=>null}",
            "terminalSelection.selectedLink({y:0,x:8},{y:0,x:8})"))
        assertEquals("null", link(
            "main.innerHTML='<div>https://a.io and https://b.io</div>';snapshot=${rows("https://a.io and https://b.io")};cols=80;hyperlinks={destination:()=>null}",
            "terminalSelection.selectedLink({y:0,x:0},{y:0,x:31})"))
        val many = (0..12).joinToString(",") { "<div>row $it</div>" }
        val manyRows = rows(*((0..12).map { "row $it" }.toTypedArray()))
        assertEquals("null", link(
            "main.innerHTML='$many';snapshot=$manyRows;cols=80;hyperlinks={destination:()=>null}",
            "terminalSelection.selectedLink({y:0,x:0},{y:12,x:1})"))
    }

    @Test fun fileAndLocalhostSelectionsNeverOfferTheSystemBrowser() {
        for (theme in listOf("dark", "light")) demo(theme) {
            point("localhost", select = true)
            waitFor("terminal.link.tab")
            compose.onNodeWithText("localhost:5173").assertIsDisplayed()
            compose.onNodeWithText("Copy Link").assertIsDisplayed()
            compose.onNodeWithTag("terminal.link.browser").assertDoesNotExist()
            compose.onNodeWithText("Cancel").performClick()
            point("App.swift", select = true)
            waitFor("terminal.link.path")
            compose.onNodeWithText("Copy Path").assertIsDisplayed()
            compose.onNodeWithTag("terminal.link.preview").assertIsDisplayed()
            compose.onNodeWithTag("terminal.link.browser").assertDoesNotExist()
            compose.onNodeWithText("Cancel").performClick()
        }
    }

    private fun waitFor(tag: String) {
        compose.waitUntil(timeoutMillis = 20_000) {
            compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag(tag).assertIsDisplayed()
    }

    private fun demo(theme: String, body: ActivityScenario<MainActivity>.() -> Unit) {
        check(BuildConfig.DEBUG)
        val demo = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val before = demo.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "terminal-links")
                putExtra("appearance", theme)
            }
            ActivityScenario.launch<MainActivity>(intent).use { it.body() }
        } finally {
            demo.edit().putString("tab", before).apply()
        }
    }

    private fun ActivityScenario<MainActivity>.evaluate(expression: String): String? {
        val done = CountDownLatch(1)
        var result: String? = null
        onActivity { activity ->
            val web = activity.window.decorView.webView()
            if (web == null) done.countDown()
            else web.evaluateJavascript(expression) { value -> result = value; done.countDown() }
        }
        check(done.await(5, TimeUnit.SECONDS)) { "No response from terminal renderer" }
        return result
    }

    private fun View.webView(): WebView? {
        if (!isShown) return null
        if (this is WebView) return this
        if (this is ViewGroup) for (i in 0 until childCount) getChildAt(i).webView()?.let { return it }
        return null
    }

    // Compose's touch dispatcher timestamps events with its virtual test
    // clock. The native one-use tap gate compares Android uptime to the real
    // MotionEvent timestamp. Dispatch through this activity only, after the
    // WebView has presented the scroll to the link. No JS click or global tap.
    private fun ActivityScenario<MainActivity>.tapLink(word: String) {
        point(word, select = false)
        val painted = CountDownLatch(1)
        onActivity { activity ->
            checkNotNull(activity.window.decorView.webView()).postVisualStateCallback(
                1L, object : WebView.VisualStateCallback() {
                    override fun onComplete(requestId: Long) { painted.countDown() }
                },
            )
        }
        check(painted.await(5, TimeUnit.SECONDS)) { "Terminal link was not painted" }
        // The visual state callback promises the next draw will contain
        // the scroll. Measure the tap in that frame, after it was submitted.
        awaitCommit(this)
        val at = point(word, select = false, scroll = false)
        val finger = MotionEvent.PointerProperties().apply {
            id = 0
            toolType = MotionEvent.TOOL_TYPE_FINGER
        }
        val position = MotionEvent.PointerCoords().apply { size = 1f }
        var downTime = 0L
        for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
            // Keep the finger down through a frame. Back-to-back dispatches
            // can otherwise share a timestamp before WebView has drawn DOWN.
            if (action == MotionEvent.ACTION_UP) awaitCommit(this)
            onActivity { activity ->
                val now = SystemClock.uptimeMillis()
                if (action == MotionEvent.ACTION_DOWN) {
                    val web = checkNotNull(activity.window.decorView.webView())
                    check(web.hasWindowFocus() && web.isShown)
                    val origin = IntArray(2)
                    web.getLocationInWindow(origin)
                    position.x = origin[0] + at.x * web.width
                    position.y = origin[1] + at.y * web.height
                    downTime = now
                }
                position.pressure = if (action == MotionEvent.ACTION_DOWN) 1f else 0f
                val event = MotionEvent.obtain(
                    downTime, now, action, 1, arrayOf(finger), arrayOf(position),
                    0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0,
                )
                try {
                    assertTrue("Terminal touch was not handled", activity.dispatchTouchEvent(event))
                } finally {
                    event.recycle()
                }
            }
        }
    }

    // Find the actual fixture text in a painted row. A selection exercises the
    // document's selectionchange handler. No synthetic Phone.link calls.
    private fun ActivityScenario<MainActivity>.point(word: String, select: Boolean, scroll: Boolean = true): Offset {
        val js = """
            (() => {
              if (typeof main === "undefined") return null;
              const word = ${JSONObject.quote(word)};
              const iterator = document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
              for (let n; (n = iterator.nextNode());) {
                const i = n.textContent.indexOf(word);
                if (i < 0) continue;
                const range = document.createRange();
                range.setStart(n,i); range.setEnd(n,i+word.length);
                let rect = range.getBoundingClientRect();
                if (!rect.width || !rect.height) return null;
                // Avoid interrupting a scroll with the first tap on an already
                // visible link. Keep it clear of the floating jump button.
                if ($scroll && (rect.top < 0 || rect.bottom > innerHeight * .85 ||
                                rect.left < 0 || rect.right > innerWidth)) {
                  n.parentElement.scrollIntoView({block:"center"});
                  rect = range.getBoundingClientRect();
                }
                if ($select) {
                  getSelection().removeAllRanges();
                  getSelection().addRange(range);
                }
                return [(rect.left+rect.width/2)/innerWidth,(rect.top+rect.height/2)/innerHeight];
              }
              return null;
            })()
        """.trimIndent()
        var result: Offset? = null
        compose.waitUntil(timeoutMillis = 30_000) {
            val answer = CompletableFuture<String?>()
            onActivity { activity ->
                val web = activity.window.decorView.webView()
                if (web == null) answer.complete(null)
                else web.evaluateJavascript(js) { answer.complete(it) }
            }
            val json = answer.get(5, TimeUnit.SECONDS)?.takeIf { it.startsWith("[") } ?: return@waitUntil false
            val point = JSONArray(json)
            result = Offset(point.getDouble(0).toFloat(), point.getDouble(1).toFloat())
            true
        }
        return checkNotNull(result)
    }
}
