package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.*
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The real composer, FileProvider, image decoder, message row and viewer in a local demo thread. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ChiefMediaDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val photo = hasTestTag("chief.media.bubble") and hasContentDescription("terminal.jpg")
    private val viewer = hasTestTag("chief.media.viewer")

    private fun bothThemes(fixture: String? = null, checkScene: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val tab = prefs.getString("tab", null)
        val agreement = prefs.getStringSet("chief.demo.agreements", null)?.toSet()
        prefs.edit().remove("chief.demo.agreements").apply()
        val directory = File(app.cacheDir, "previews/${UUID.randomUUID()}")
        try {
            val attachment = fixture?.let { name ->
                check(directory.mkdirs())
                val file = File(directory, name)
                if (name == "empty.jpg") check(file.createNewFile())
                else InstrumentationRegistry.getInstrumentation().context.assets.open(name).use { input ->
                    file.outputStream().use { output -> input.copyTo(output) }
                }
                FileProvider.getUriForFile(app, app.packageName + ".files", file).toString()
            }
            for (theme in listOf("light", "dark")) {
                val intent = Intent(app, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                    putExtra("screen", "chief-media")
                    putExtra("appearance", theme)
                }
                ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                    if (attachment == null) {
                        await(hasTestTag("chief.media.draft") and hasContentDescription("terminal.jpg"))
                    } else scenario.onActivity { activity ->
                        // Use the production row directly for media that the platform picker cannot
                        // be asked to supply deterministically. This session never opens a transport.
                        activity.setContent {
                            val scope = rememberCoroutineScope()
                            val session = remember {
                                val identity = IdentityService(app)
                                ChiefSession(true, "chief-empty", null, null,
                                    LiveSession(identity, prefs, true), identity, prefs, scope)
                            }
                            MaterialTheme(colorScheme = if (theme == "dark") darkColorScheme() else lightColorScheme()) {
                                Surface {
                                    Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.Center) {
                                        // The real loading spinner reads the host's per-role preferences.
                                        CompositionLocalProvider(LocalPrefs provides prefs, LocalDemo provides true) {
                                            ChiefMessageRow(ChiefBubble("media", "Recorded it on the Mac.", attachment = attachment),
                                                session, null, MaterialTheme.colorScheme.primary, 1f, 0f, false, {}, {})
                                        }
                                    }
                                }
                            }
                        }
                    }
                    checkScene()
                }
            }
        } finally {
            if (directory.exists()) directory.deleteRecursively()
            prefs.edit().putString("tab", tab).putStringSet("chief.demo.agreements", agreement).apply()
        }
    }

    private fun await(matcher: SemanticsMatcher): SemanticsNodeInteraction {
        compose.waitUntil(12_000) {
            compose.onAllNodes(matcher).fetchSemanticsNodes().size == 1
        }
        return compose.onNode(matcher).assertIsDisplayed()
    }

    private fun sendPhoto(): SemanticsNodeInteraction {
        compose.onNodeWithContentDescription("Send").performClick()
        val bubble = await(photo)
        compose.onNodeWithTag("chief.media.draft").assertDoesNotExist()
        return bubble
    }

    /** Capture after two identical frames so the media flight's final bitmap
     * and rounded clip are both settled before comparing close/restore. */
    private fun stableCapture(node: SemanticsNodeInteraction): Bitmap {
        var previous: Bitmap? = null
        var stable: Bitmap? = null
        compose.waitUntil(2_000) {
            val current = node.captureToImage().asAndroidBitmap()
            val wasStable = previous?.sameAs(current) == true
            previous = current
            if (wasStable) stable = current
            wasStable
        }
        return requireNotNull(stable ?: previous)
    }

    @Test fun captionPrecedesAttachment() = bothThemes("chief-test.mp4") {
        val caption = "Recorded it on the Mac."
        val bubble = await(hasTestTag("chief.media.bubble") and hasContentDescription("chief-test.mp4"))
        compose.onNodeWithContentDescription("Play").assertIsDisplayed()
        val text = compose.onNodeWithText(caption).assertIsDisplayed().fetchSemanticsNode()
        val image = bubble.fetchSemanticsNode()
        assertTrue("Caption must be above the video", text.boundsInRoot.bottom <= image.boundsInRoot.top)
        // Both parts must remain accessible in TalkBack's top-to-bottom reading order.
        assertTrue(text.boundsInRoot.height > 0f && image.boundsInRoot.height > 0f)
    }

    @Test fun videoPlaysAndReturnsToPoster() = bothThemes("chief-test.mp4") {
        val poster = hasTestTag("chief.media.bubble") and hasContentDescription("chief-test.mp4")
        val tile = await(poster)
        val bounds = tile.fetchSemanticsNode().boundsInRoot
        tile.performClick()
        await(viewer)
        await(hasContentDescription("Pause")).performClick()
        compose.onNodeWithContentDescription("Seek video").assertIsDisplayed()
        compose.onNodeWithContentDescription("Play").performClick()
        await(hasContentDescription("Pause"))
        compose.onNodeWithTag("artifact.close").performClick()
        compose.onNode(viewer).assertDoesNotExist()
        assertEquals(bounds, await(poster).fetchSemanticsNode().boundsInRoot)
        compose.onNodeWithContentDescription("Play").assertIsDisplayed()
    }

    @Test fun missingPhotoIsNeverABlankBalloon() = bothThemes("empty.jpg") {
        await(hasTestTag("chief.media.bubble") and hasContentDescription("Photo unavailable"))
        compose.onNodeWithContentDescription("empty.jpg").assertDoesNotExist()
    }

    @Test fun replyWorksWithoutLoadedParent() = bothThemes {
        val orphan = "Still can’t answer that."
        // The merged node begins in the leading Teams strip. Swipe from the
        // incoming balloon's reply area, as in ChiefGestureDeviceTest.
        compose.onNodeWithText(orphan).performTouchInput { swipeRight(startX = 32.dp.toPx()) }
        compose.onNodeWithText("Build Fleet").assertDoesNotExist()
        await(hasContentDescription("Cancel reply"))
        compose.onNodeWithTag("chief.replyThread").assertIsDisplayed()
        compose.onNodeWithText(orphan).assertIsDisplayed()
        compose.onNodeWithText("Original message").assertDoesNotExist()
        compose.onNodeWithContentDescription("Cancel reply").performClick().assertDoesNotExist()
    }

    @Test fun decodedPhotoAcceptsSwipeReply() = bothThemes {
        val bubble = sendPhoto()
        val pixels = bubble.captureToImage().asAndroidBitmap()
        assertTrue("Photo must be decoded, not a blank tile", (1..8).flatMap { x ->
            (1..8).map { y -> pixels.getPixel(pixels.width * x / 9, pixels.height * y / 9) }
        }.distinct().size > 3)
        bubble.performTouchInput { swipeRight() }
        await(hasContentDescription("Cancel reply")).performClick()
        compose.onNode(viewer).assertDoesNotExist()
        compose.onNode(photo).assertIsDisplayed()
    }

    @Test fun shortDragStaysAndLongDragDismisses() = bothThemes {
        sendPhoto().performClick()
        val page = await(viewer)
        page.performTouchInput {
            swipe(center, center + Offset(0f, 48.dp.toPx()), durationMillis = 450)
        }
        page.assertIsDisplayed()
        compose.onNodeWithTag("artifact.close").assertIsDisplayed()
        val before = page.fetchSemanticsNode().boundsInRoot
        val media = compose.onNodeWithTag("chief.media.flight")
        val original = media.fetchSemanticsNode().boundsInRoot
        page.performTouchInput {
            down(Offset(center.x, height * .2f))
            moveTo(Offset(center.x, height * .3f), delayMillis = 100)
            moveTo(Offset(center.x, height * .5f), delayMillis = 200)
        }
        assertEquals("The background must stay in place", before, page.fetchSemanticsNode().boundsInRoot)
        assertTrue("Only the photo moves down", media.fetchSemanticsNode().boundsInRoot.top > original.top)
        compose.onAllNodesWithContentDescription("terminal.jpg").assertCountEquals(1)
        page.performTouchInput {
            moveTo(Offset(center.x, height * .8f), delayMillis = 200)
            up()
        }
        compose.onNode(viewer).assertDoesNotExist()
        await(photo)
    }

    @Test fun closeRestoresOnlyOnePhoto() = bothThemes {
        val bubble = sendPhoto()
        // The message tile enters the tree before its background decoder has
        // produced a bitmap. Wait for the loading tile to disappear before
        // taking the reference capture, otherwise its animation can be
        // compared with the later decoded image after closing the viewer.
        compose.waitUntil(12_000) {
            compose.onAllNodesWithTag("chief.media.loading", useUnmergedTree = true)
                .fetchSemanticsNodes().isEmpty()
        }
        val initial = bubble.fetchSemanticsNode().boundsInRoot
        val image = stableCapture(bubble)
        bubble.performClick()
        await(viewer)
        compose.onNodeWithTag("artifact.close").performClick()
        compose.onNode(viewer).assertDoesNotExist()
        val restored = await(photo)
        compose.onAllNodesWithContentDescription("terminal.jpg").assertCountEquals(1)
        assertEquals(initial, restored.fetchSemanticsNode().boundsInRoot)
        compose.waitUntil(12_000) {
            compose.onAllNodesWithTag("chief.media.loading", useUnmergedTree = true)
                .fetchSemanticsNodes().isEmpty()
        }
        val restoredImage = stableCapture(restored)
        assertTrue("The returned photo must match its original pixels", image.sameAs(restoredImage))
    }
}
