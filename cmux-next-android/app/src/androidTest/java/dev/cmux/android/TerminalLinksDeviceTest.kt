package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.click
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

    @Test fun tappingAPublicAddressAsksBeforeLeavingTheTerminal() = demo("light") {
        val at = point("cmux.com", select = false)
        compose.onNodeWithTag("terminal-grid").performTouchInput {
            click(Offset(at.x * width, at.y * height))
        }
        waitFor("terminal.link.phone")
        compose.onNodeWithTag("terminal.link.browser").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithTag("terminal-grid").assertIsDisplayed()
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

    private fun View.webView(): WebView? {
        if (!isShown) return null
        if (this is WebView) return this
        if (this is ViewGroup) for (i in 0 until childCount) getChildAt(i).webView()?.let { return it }
        return null
    }

    // Find the actual fixture text in a painted row. A selection exercises the
    // document's selectionchange handler. No synthetic Phone.link calls.
    private fun ActivityScenario<MainActivity>.point(word: String, select: Boolean): Offset {
        val js = """
            (() => {
              if (typeof main === "undefined") return null;
              const word = ${JSONObject.quote(word)};
              const iterator = document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
              for (let n; (n = iterator.nextNode());) {
                const i = n.textContent.indexOf(word);
                if (i < 0) continue;
                n.parentElement.scrollIntoView({block:"center"});
                const range = document.createRange();
                range.setStart(n,i); range.setEnd(n,i+word.length);
                const rect = range.getBoundingClientRect();
                if (!rect.width || !rect.height) return null;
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
