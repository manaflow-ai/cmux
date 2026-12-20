package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentRowsDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
    private val transcript get() = ui.onNodeWithTag("agent.transcript")
    private val tab get() = ui.onNodeWithTag("workspace.tabs.active")
    private fun launch(scene: String, appearance: String = "dark", body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val oldTab = prefs.getString("tab", null)
        val wrap = prefs.takeIf { it.contains("wrapCode") }?.getBoolean("wrapCode", false)
        val paging = prefs.getString("devswitch.tabs.contentPaging", null)
        try {
            prefs.edit().putBoolean("wrapCode", false).putString("devswitch.tabs.contentPaging", "on").apply()
            val intent = Intent(app, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", appearance)
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitUntil(12_000) {
                    ui.onAllNodesWithTag("agent.transcript").fetchSemanticsNodes().isNotEmpty()
                }
                body(it)
            }
        } finally {
            val editor = prefs.edit().putString("tab", oldTab).putString("devswitch.tabs.contentPaging", paging)
            if (wrap == null) editor.remove("wrapCode") else editor.putBoolean("wrapCode", wrap)
            editor.apply()
        }
    }

    @Test fun transcriptUsesPhoneGroundInBothAppearances() {
        for (appearance in listOf("light", "dark")) launch("agent-incoming", appearance) {
            val expected = if (appearance == "dark") 0f else 1f
            val image = transcript.assertIsDisplayed().captureToImage().toPixelMap()
            for (fraction in listOf(.1f, .3f, .5f, .8f)) {
                val pixel = image[image.width / 50, (fraction * image.height).toInt()]
                assertEquals(expected, pixel.red, .04f)
                assertEquals(expected, pixel.green, .04f)
                assertEquals(expected, pixel.blue, .04f)
            }
        }
    }

    @Test fun senderOccursOnceAndCopyGlyphReturnsToRest() {
        for (appearance in listOf("dark", "light")) {
            launch("agent-incoming", appearance) {
                val chief = AgentExamples.rows("agent-incoming").single { it.chief }
                val description = "From Chief: ${chief.text}"
                transcript.performScrollToNode(hasContentDescription(description))
                ui.onAllNodesWithText("Chief", useUnmergedTree = true).assertCountEquals(1)
                ui.onNodeWithContentDescription(description).assertIsDisplayed()
            }
            launch("agent-scroll", appearance) {
                val glyph = ui.onNodeWithContentDescription("Copy code", useUnmergedTree = true)
                val header = ui.onNodeWithTag("agent.code.language", useUnmergedTree = true)
                val size = glyph.assertIsDisplayed().fetchSemanticsNode().boundsInRoot.size
                assertEquals(header.fetchSemanticsNode().boundsInRoot.size, size)
                ui.mainClock.autoAdvance = false
                try {
                    ui.onNodeWithContentDescription("Copy code").performClick()
                    ui.mainClock.advanceTimeBy(300)
                    ui.onNodeWithContentDescription("Copied").assertIsDisplayed()
                    ui.mainClock.advanceTimeBy(2000)
                    ui.onNodeWithContentDescription("Copy code").assertIsDisplayed()
                    ui.onNodeWithContentDescription("Copied").assertDoesNotExist()
                } finally {
                    ui.mainClock.autoAdvance = true
                }
            }
        }
    }

    @Test fun recordedPhotosOpenAndSwipeWithoutReadingFilenamesAsPaths() = launch("agent-scroll") { scenario ->
        val image = requireNotNull(AgentExamples.rows("agent-incoming").last().promptImage)
        val bytes = java.util.Base64.getDecoder().decode(image.data)
        val digest = PairProof.hex(java.security.MessageDigest.getInstance("SHA-256").digest(bytes))
        val pictures = List(4) { index -> AgentRecordedImage(index, digest, "Picture $index") }
        val prompt = AgentRow(
            "prompt:test", AgentRowKind.PROMPT, "See attached", recordedImages = pictures,
            attachments = listOf("notes.txt"), attachmentPaths = listOf("/work/notes.txt"),
        )
        val reads = java.util.concurrent.atomic.AtomicInteger()
        val files = java.util.concurrent.atomic.AtomicInteger()
        val loader = AgentPromptImages("chat", "mac", { it === prompt }) { _, _, _ ->
            reads.incrementAndGet()
            org.json.JSONObject().put("mimeType", image.mimeType).put("data", image.data)
        }
        // This isolated host replaces LiveProvider. The outgoing prompt still
        // resolves its bubble through the appearance store.
        val appearance = MacAppearanceThemeStore(MacAppearanceCache(app.cacheDir.resolve("test-agent-photos")))
        scenario.onActivity { activity ->
            activity.setContent {
                CompositionLocalProvider(LocalMacAppearance provides appearance) {
                    MaterialTheme {
                        Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                            AgentMessage(prompt, "", false, null, act = {
                                if (it == AgentAction.ATTACHMENT) files.incrementAndGet()
                            }, answer = {}, promptImages = loader)
                        }
                    }
                }
            }
        }
        fun awaitPhoto(tag: String) {
            ui.waitUntil(8_000) { ui.onAllNodesWithTag(tag, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        }
        awaitPhoto("agent.photo.2.288")
        ui.onNodeWithText("+1").assertIsDisplayed()
        ui.onNodeWithContentDescription("Image, Picture 2, 1 more").performClick()
        awaitPhoto("agent.photo.2.1536")
        ui.onNodeWithTag("agent.photo.pages").performTouchInput { swipeLeft() }
        awaitPhoto("agent.photo.3.1536")
        ui.onNodeWithText("4 / 4").assertIsDisplayed()
        ui.onNodeWithContentDescription("Close image").performClick()
        ui.onNodeWithText("notes.txt").performClick()
        assertEquals(1, files.get())
        assertEquals(1, reads.get())
        assertNull(decodeAgentBitmap(bytes, "image/jpeg", 600))
        assertNull(decodeAgentBitmap(bytes, "image/png", 0))
    }

    @Test fun pressingToolDisclosureDoesNotWashTheRow() = launch("agent-tools", "light") {
        val row = ui.onNodeWithText("MCP")
        val resting = row.assertIsDisplayed().captureToImage().asAndroidBitmap()
        row.performTouchInput { down(center); advanceEventTime(160) }
        try {
            ui.mainClock.advanceTimeBy(180)
            assertTrue(resting.sameAs(row.captureToImage().asAndroidBitmap()))
        } finally {
            row.performTouchInput { up() }
        }
        ui.onNodeWithText("The tool could not reach its server.").assertIsDisplayed()
        row.performClick()
        ui.onNodeWithText("The tool could not reach its server.").assertDoesNotExist()
    }

    private fun touchStart(text: String) {
        ui.onNodeWithText(text, useUnmergedTree = true).assertIsDisplayed().performTouchInput {
            click(Offset(width * .06f, centerY))
        }
    }

    @Test fun linksUseWebHandlerRustNavigationAndArtifactReview() {
        launch("agent-links") { scenario ->
            // Intercept only the final system handoff. This test never opens an external browser.
            val opened = java.util.concurrent.CopyOnWriteArrayList<String>()
            val handler = object : UriHandler {
                override fun openUri(uri: String) { opened.add(uri) }
            }
            scenario.onActivity { activity ->
                activity.setContent {
                    CompositionLocalProvider(LocalUriHandler provides handler, LocalPrefs provides prefs) {
                        MaterialTheme {
                            Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                                AgentMessage(
                                    AgentExamples.rows("agent-links").single(), "", false, null,
                                    act = { fail("Link opened row menu") }, answer = {},
                                )
                            }
                        }
                    }
                }
            }
            touchStart("Open web")
            ui.waitUntil(5_000) { opened.isNotEmpty() }
            ui.runOnIdle { assertEquals(listOf("https://example.com"), opened) }
        }
        launch("agent-links") {
            touchStart("Open ghostty")
            ui.waitUntil(8_000) {
                ui.onAllNodes(hasTestTag("workspace.tabs.active") and hasText("Resolve merge conflicts"))
                    .fetchSemanticsNodes().isNotEmpty()
            }
            tab.assertIsDisplayed()
        }
        launch("agent-links") {
            touchStart("Read report")
            ui.onNodeWithText("Changes").assertIsDisplayed()
            ui.onNodeWithText("transport-report.html", substring = true).assertIsDisplayed()
        }
    }

    @Test fun horizontalContentScrollsBeforePagingAtItsEdge() = launch("agent-scroll") {
        for (tag in listOf("agent.code.scroll", "agent.table.scroll")) {
            val child = ui.onNodeWithTag(tag, useUnmergedTree = true).assertIsDisplayed()
            val range = child.fetchSemanticsNode().config[SemanticsProperties.HorizontalScrollAxisRange]
            assertTrue("Expected overflow for $tag", range.maxValue() > 0f)
            assertEquals(0f, range.value(), .01f)
            child.performTouchInput { swipeLeft() }
            ui.waitForIdle()
            assertTrue("The drag must move $tag", range.value() > 0f)
            tab.assertTextContains("Refactor transport layer")
        }
        val code = ui.onNodeWithTag("agent.code.scroll", useUnmergedTree = true)
        val range = code.fetchSemanticsNode().config[SemanticsProperties.HorizontalScrollAxisRange]
        code.performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.ScrollBy) {
            it(range.maxValue(), 0f)
        }
        ui.waitForIdle()
        assertEquals(range.maxValue(), range.value(), 1f)
        code.performTouchInput { swipeLeft() }
        tab.assertTextContains("zsh")
    }

    @Test fun longPressSelectsInPlaceWithCopyLookupAndShare() = launch("agent-incoming") {
        val text = "Please rebase #36125 on feat-cmux-next and post the exact-head build."
        transcript.performScrollToNode(hasText(text))
        val line = ui.onNodeWithText(text, useUnmergedTree = true)
        val bounds = line.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        line.performTouchInput { longClick(Offset(width * .16f, centerY)) }
        ui.onNodeWithTag("agent.selection.copy").assertIsDisplayed()
        ui.onNodeWithTag("agent.selection.lookup").assertIsDisplayed()
        ui.onNodeWithTag("agent.selection.share").assertIsDisplayed()
        assertEquals(bounds, line.fetchSemanticsNode().boundsInRoot)
        ui.onNodeWithText("Select text").assertDoesNotExist()
        ui.onNodeWithTag("agent.selection.copy").performClick()
        ui.onNodeWithTag("agent.selection.copy").assertDoesNotExist()
        assertEquals(bounds, line.fetchSemanticsNode().boundsInRoot)
    }
}
