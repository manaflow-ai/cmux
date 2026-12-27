package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.os.Build
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.Lifecycle
import androidx.test.espresso.Espresso.pressBack
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * FlowSuite coverage for the Chief conversation chrome and composer. Each test
 * opens an isolated debug demo scene so it never contacts a Mac or sends a
 * message. The assertions intentionally use the stable accessibility tags
 * shared with the screenshot capture harness.
 */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ChiefComposerDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun launch(scene: String, appearance: String = "light", verify: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", appearance)
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                verify(it)
            }
        } finally {
            prefs.edit().putString("tab", oldTab).apply()
        }
    }

    private fun tag(name: String) = compose.onNodeWithTag(name)
    private fun text(value: String) = compose.onNodeWithText(value)
    private fun awaitTag(name: String) {
        compose.waitUntil(10_000) {
            compose.onAllNodesWithTag(name).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun assertDocked(scenario: ActivityScenario<MainActivity>) {
        val ime = WindowInsetsCompat.Type.ime()
        compose.waitUntil(10_000) {
            var keyboardTop = 0
            scenario.onActivity { activity ->
                val view = activity.window.decorView
                val insets = ViewCompat.getRootWindowInsets(view)
                if (insets != null && insets.isVisible(ime) && insets.getInsets(ime).bottom > 0) {
                    keyboardTop = view.height - insets.getInsets(ime).bottom
                }
            }
            val controls = tag("chief.controls").fetchSemanticsNode().boundsInWindow
            keyboardTop > 0 && kotlin.math.abs(controls.bottom - keyboardTop) <= 2f
        }
        tag("shell.tab.chief").assertIsNotDisplayed()
        tag("shell.search").assertIsNotDisplayed()
        tag("chief.composer").assertIsDisplayed()
    }

    /** CH-02, GE-09 chief-composer-keyboard-relayout */
    @Test fun chiefComposerKeyboardRelayoutKeepsControlsAndTranscript() = launch("chief-keyboard") { scenario ->
        awaitTag("chief.composer")
        assertDocked(scenario)
        tag("chief.composer").performTextInput("First line\nSecond line")
        assertDocked(scenario)
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInRoot
        val transcript = tag("chief.transcript").fetchSemanticsNode().boundsInRoot
        assertTrue("field is above controls", field.bottom <= controls.bottom + 2f)
        assertTrue("transcript remains above composer", transcript.bottom <= field.top + 2f)
        assertTrue("composer is inside the visible window", field.top >= 0f && controls.bottom > controls.top)
    }

    @Test fun closingTheKeyboardRestoresTabsOnTheSameChiefDraft() = launch("chief") { scenario ->
        awaitTag("chief.composer")
        tag("shell.tab.chief").assertIsDisplayed().assertIsSelected()
        tag("chief.composer").performClick().performTextInput("Keep my draft")
        assertDocked(scenario)
        val ime = WindowInsetsCompat.Type.ime()
        scenario.onActivity { ViewCompat.getWindowInsetsController(it.window.decorView)?.hide(ime) }
        compose.waitUntil(10_000) {
            var hidden = false
            scenario.onActivity {
                hidden = ViewCompat.getRootWindowInsets(it.window.decorView)?.isVisible(ime) == false
            }
            hidden && tag("shell.tab.chief").isDisplayed()
        }
        tag("shell.tab.chief").assertIsSelected()
        tag("shell.search").assertIsDisplayed()
        tag("chief.composer").assertTextContains("Keep my draft")
        val bar = tag("shell.tab.chief").fetchSemanticsNode().boundsInWindow
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInWindow
        assertTrue("composer clears the restored tabs", controls.bottom <= bar.top)
    }

    /** chief-return-keeps-place counterpart: a real lifecycle background/return
     * keeps the unsent text and restores an active editor that can take input. */
    @Test fun chiefReturnKeepsDraftAndComposerKeyboardReadyAfterLifecycleReturn() = launch("chief") { scenario ->
        awaitTag("chief.composer")
        val composer = tag("chief.composer")
        composer.performClick().performTextInput("Keep this after return")
        assertDocked(scenario)
        scenario.moveToState(Lifecycle.State.CREATED)
        scenario.moveToState(Lifecycle.State.RESUMED)
        compose.waitUntil(10_000) { composer.isDisplayed() }
        composer.assertTextContains("Keep this after return")
        assertDocked(scenario)
        // Lifecycle return restores the active editor. Keep that focus intent
        // and append through the IME. Clicking again would place the caret at
        // the tap coordinate and make the assertion depend on layout width.
        composer.assertIsFocused()
        composer.performTextInput(" and type")
        composer.assertTextEquals("Keep this after return and type")
    }

    @Test fun failedTurnAlsoKeepsTheComposerAboveTheKeyboard() = launch("chief-turn-failed") { scenario ->
        awaitTag("chief.composer")
        assertDocked(scenario)
    }

    /** CH-02 chief-composer-second-line */
    @Test fun chiefComposerSecondLineKeepsFieldAndSendAction() = launch("chief-keyboard") {
        awaitTag("chief.field")
        val before = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        tag("chief.composer").performClick()
        tag("chief.composer").performTextInput("first line\nsecond line")
        compose.waitForIdle()
        val after = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        assertTrue("multiline composer grows", after > before)
        tag("chief.controls").assertIsDisplayed()
        compose.onNodeWithContentDescription("Send").assertIsDisplayed().performClick()
        compose.waitForIdle()
        text("first line\nsecond line").assertIsDisplayed()
    }

    /** composer-no-scroll-indicator: Compose's BasicTextField remains a
     * bounded editor without exposing a vertical scrollbar while a long draft
     * is entered. */
    @Test fun chiefComposerLongDraftHasNoScrollIndicatorSemantics() = launch("chief-keyboard") {
        awaitTag("chief.composer")
        tag("chief.composer").performTextReplacement((1..20).joinToString("\n") { "line $it" })
        compose.waitForIdle()
        val semantics = tag("chief.composer").fetchSemanticsNode().config
        assertTrue("composer is not a scrolling container", !semantics.contains(androidx.compose.ui.semantics.SemanticsProperties.VerticalScrollAxisRange))
    }

    /** composer-pull-follows-finger: the composer bar's production modifier
     * follows a downward IME pull and returns to rest after release. */
    @Test fun chiefComposerPullGestureKeepsBarWithinVisibleWindow() = launch("chief-keyboard") { scenario ->
        awaitTag("chief.controls")
        // The controls exist before the IME opens. Measure from the docked
        // position so keyboard entry cannot be mistaken for an upward jump.
        assertDocked(scenario)
        val before = tag("chief.controls").fetchSemanticsNode().boundsInWindow
        tag("chief.controls").performTouchInput {
            swipe(center, center + androidx.compose.ui.geometry.Offset(0f, 48f), 300)
        }
        // IME dismissal and the pull spring settle on separate frames. Wait for
        // a measured, non-empty bar before checking its final placement.
        compose.waitUntil(2_000) {
            val bounds = tag("chief.controls").fetchSemanticsNode().boundsInWindow
            bounds.bottom > bounds.top
        }
        val after = tag("chief.controls").fetchSemanticsNode().boundsInWindow
        assertTrue("composer remains visible after pull", after.bottom > after.top && after.top >= before.top - 8f)
    }

    /** CH-02 chief-field-glass-over-messages */
    @Test fun chiefFieldGlassOverMessagesHasStableLayerOrder() = launch("chief") {
        awaitTag("chief.transcript")
        val transcript = tag("chief.transcript").fetchSemanticsNode().boundsInRoot
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        val header = tag("chief.header").fetchSemanticsNode().boundsInRoot
        assertTrue("header is above transcript", header.top >= transcript.top - 2f && header.bottom < transcript.bottom)
        assertTrue("field follows transcript", transcript.top < field.top)
        assertTrue("transcript and field share the screen", transcript.right >= field.left)
    }

    /** CH-02 chief-field-rim-steady */
    @Test fun chiefFieldRimSteadyIsAccessibleAsOneField() = launch("chief") {
        awaitTag("chief.field")
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        val composer = tag("chief.composer").fetchSemanticsNode().boundsInRoot
        assertTrue("input stays inside its rim", composer.left >= field.left && composer.right <= field.right)
        assertTrue("rim has a usable touch target", field.width >= 44f && field.height >= 40f)
    }

    /** CH-02 chief-field-steady-height */
    @Test fun chiefFieldSteadyHeightExposesComposerControls() = launch("chief") {
        awaitTag("chief.field")
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInRoot
        assertTrue("field and controls align", field.bottom <= controls.bottom + 4f)
        tag("chief.composer").performTextInput("A single line")
        compose.waitForIdle()
        val singleLine = tag("chief.field").fetchSemanticsNode().boundsInRoot
        assertTrue("typing one line keeps height", kotlin.math.abs(field.height - singleLine.height) <= 1f)
        assertTrue("controls are not clipped", controls.left >= 0f && controls.right > controls.left)
    }

    /** CH-02 chief-message-box-side-tab-bar */
    @Test fun chiefMessageBoxLeavesSideTabBarRoom() = launch("chief") {
        awaitTag("chief.header")
        val header = tag("chief.header").fetchSemanticsNode().boundsInRoot
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        assertTrue("header is inset from the window", header.left >= 0f && header.right > header.left)
        assertTrue("message box leaves header room", field.top > header.top)
        tag("shell.tab.chief").assertIsSelected()
    }

    /** GE-09 composer-field-touch-light */
    @Test fun composerFieldTouchLightFocusesTheInput() = launch("chief-keyboard") {
        awaitTag("chief.composer")
        tag("chief.composer").performClick()
        tag("chief.composer").assertIsFocused()
        tag("chief.field").assertIsDisplayed()
    }

    /** GE-09 composer-grow-and-controls */
    @Test fun composerGrowAndControlsRemainVisibleAfterText() = launch("chief-keyboard") {
        awaitTag("chief.composer")
        val before = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        tag("chief.composer").performTextInput("A long draft that grows the composer while keeping the add and send controls visible.")
        compose.waitForIdle()
        val after = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        assertTrue("composer grows for wrapped text", after >= before)
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInRoot
        assertTrue("controls remain visible after growth", controls.bottom > controls.top)
    }

    /** GE-09 composer-menus-stable */
    @Test fun composerMenusStableExposeAttachmentAndSkillsActions() = launch("chief") {
        awaitTag("chief.controls")
        compose.onNodeWithContentDescription("Add").performClick()
        text("Photos and videos").assertIsDisplayed()
        text("Files").assertIsDisplayed()
        text("Skills").assertIsDisplayed()
        pressBack()
        text("Photos and videos").assertDoesNotExist()
        tag("chief.controls").assertIsDisplayed()
    }

    /** GE-09 composer-tall-glass-rim */
    @Test fun composerTallGlassRimSurvivesMultilineDraft() = launch("chief-keyboard") {
        awaitTag("chief.composer")
        val before = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        tag("chief.composer").performTextInput((1..16).joinToString("\n") { "line $it" })
        compose.waitForIdle()
        val after = tag("chief.field").fetchSemanticsNode().boundsInRoot.height
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInRoot
        assertTrue("tall field grows", after > before)
        assertTrue("controls remain unclipped", controls.bottom > controls.top)
        assertTrue("field stays aligned with controls", tag("chief.field").fetchSemanticsNode().boundsInRoot.bottom <= controls.bottom + 4f)
    }

    /** GE-09 chat-content-pinned-to-composer */
    @Test fun chatContentPinnedToComposerKeepsLatestReplyVisible() = launch("chief-reply") { scenario ->
        awaitTag("chief.replyThread")
        assertDocked(scenario)
        val transcript = tag("chief.transcript").fetchSemanticsNode().boundsInRoot
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        assertTrue("latest reply has transcript room", transcript.bottom <= field.top + 2f)
        tag("chief.composer").assertIsDisplayed()
        compose.onNodeWithContentDescription("Cancel reply").assertIsDisplayed()
        tag("chief.composer").assertIsFocused()
        tag("chief.message.finished").assertIsDisplayed()
        tag("chief.message.approval").assertDoesNotExist()
        tag("chief.receipt").assertIsDisplayed().assertTextContains("Read")
        text("Today 5:54 AM").assertIsDisplayed()
        val latest = tag("chief.message.thanks").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue("reply stays above composer", latest.bottom <= field.top + 2f)
        tag("chief.composer").performTextInput("Keep this reply")
        compose.onNodeWithContentDescription("Cancel reply").performClick()
        tag("chief.replyThread").assertDoesNotExist()
        tag("chief.composer").assertTextContains("Keep this reply")
        tag("chief.message.approval").assertIsDisplayed()
    }

    private fun captureReplyQuote(theme: String, scale: Int, count: Int) {
        if (InstrumentationRegistry.getArguments().getString("captureReplyQuotes") != "1") return
        check(BuildConfig.DEBUG && Build.HARDWARE in setOf("goldfish", "ranchu", "cuttlefish"))
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val directory = File(app.filesDir, "reply-quote-evidence")
        check(directory.isDirectory || directory.mkdir())
        val bitmap = compose.onRoot().captureToImage().asAndroidBitmap()
        File(directory, "$theme-$scale-$count.png").outputStream().use {
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    }

    private fun checkReplyQuote(parent: ChiefBubble, count: Int) {
        val label = if (count == 1) "1 Reply" else "2 Replies"
        compose.onNodeWithContentDescription("${parent.body}, $label").assertIsDisplayed()
        val body = compose.onNodeWithText(parent.body, useUnmergedTree = true)
            .assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val counter = compose.onNodeWithText(label, useUnmergedTree = true)
            .assertIsDisplayed().assertTextEquals(label).fetchSemanticsNode().boundsInRoot
        val bubble = tag("chief.message.answer").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue("Reply count must clear both balloons", body.bottom <= counter.top && counter.bottom <= bubble.top)
    }

    /** reply-quote-line-gap. Keep the three font scales local to this row. */
    @Test fun replyQuoteShowsTheAccessibleThreadCountAboveTheSwipeableReply() {
        val parent = ChiefBubble("parent", "Browser Dark Mode now follows the app.", seq = 1)
        val first = ChiefBubble("first", "First answer", mine = true, replyTo = parent.id, seq = 2)
        val other = ChiefBubble("other", "Another topic", seq = 3)
        val answer = ChiefBubble("answer", "That works for me", mine = true, replyTo = parent.id, seq = 4)
        for (theme in listOf("light", "dark")) launch("chief-empty", theme) { scenario ->
            val scale = mutableStateOf(1f)
            val transcript = mutableStateOf(listOf(parent, other, answer))
            var replies = 0
            scenario.onActivity { activity ->
                val prefs = activity.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
                activity.setContent {
                    val scope = rememberCoroutineScope()
                    val session = remember {
                        val identity = IdentityService(activity.applicationContext)
                        ChiefSession(true, "chief-empty", null, null, LiveSession(identity, prefs, true), identity, prefs, scope)
                    }
                    val rows = transcript.value
                    val indexed = rows.associateBy { it.id }
                    val quote = requireNotNull(chiefInlineQuote(rows.last(), other, indexed))
                    val density = Density(LocalDensity.current.density, scale.value)
                    CompositionLocalProvider(LocalDensity provides density, LocalPrefs provides prefs, LocalDemo provides true) {
                        val scheme = if (theme == "dark") {
                            darkColorScheme(background = Color.Black, primary = Color(0xff0a84ff))
                        } else lightColorScheme(background = Color.White, primary = Color(0xff007aff))
                        MaterialTheme(colorScheme = scheme) {
                            Surface(color = scheme.background) {
                                Box(Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 16.dp),
                                    contentAlignment = Alignment.Center) {
                                    ChiefMessageRow(
                                        row = rows.last(), session = session, accent = Color(0xff1696fa),
                                        quote = quote.body, quoteMine = quote.mine,
                                        quoteReplies = chiefReplyCounts(indexed).getValue(quote.id),
                                        zoom = 1f, offset = 0f, showRead = false, reply = { replies++ }, options = {},
                                    )
                                }
                            }
                        }
                    }
                }
            }
            for (size in listOf(80, 100, 160)) {
                compose.runOnIdle { scale.value = size / 100f }
                for (count in 1..2) {
                    compose.runOnIdle {
                        transcript.value = if (count == 1) listOf(parent, other, answer) else listOf(parent, first, other, answer.copy(replyTo = first.id))
                    }
                    checkReplyQuote(parent, count)
                    captureReplyQuote(theme, size, count)
                }
            }
            tag("chief.message.answer").performTouchInput { swipeRight(startX = width * .1f) }
            compose.runOnIdle { assertEquals(1, replies) }
        }
    }

    /** reply-to-reply-in-thread */
    @Test fun replyToAReplyAppearsInTheOpenThread() {
        for (appearance in listOf("light", "dark")) launch("chief", appearance) { scenario ->
            awaitTag("chief.message.thanks")
            tag("chief.message.approval").assertIsDisplayed()
            // Swipe the reply itself. The chief-reply fixture targets its parent.
            tag("chief.message.thanks").assertIsDisplayed().performTouchInput {
                swipeRight(startX = width * .1f)
            }
            awaitTag("chief.replyThread")
            assertDocked(scenario)
            val inThread = hasAnyAncestor(hasTestTag("chief.replyThread"))
            compose.onNode(hasTestTag("chief.message.finished") and inThread).assertIsDisplayed()
            compose.onNode(hasTestTag("chief.message.thanks") and inThread).assertIsDisplayed()
            tag("chief.message.approval").assertDoesNotExist()

            val message = "Please share the build"
            tag("chief.composer").assertIsFocused().performTextInput(message)
            compose.onNodeWithContentDescription("Send").performClick()
            tag("chief.replyThread").assertIsDisplayed()
            compose.onNode(hasText(message) and inThread).assertIsDisplayed()
            compose.onNode(hasTestTag("chief.message.thanks") and inThread).assertIsDisplayed()
            compose.onNode(hasTestTag("chief.message.finished") and inThread).assertIsDisplayed()
            tag("chief.message.approval").assertDoesNotExist()
        }
    }

    @Test fun sendingRepliesKeepsTheThreadOpenUntilDismissed() = launch("chief-reply") {
        awaitTag("chief.replyThread")
        repeat(2) { n ->
            val message = "Please confirm $n"
            tag("chief.composer").performTextInput(message)
            compose.onNodeWithContentDescription("Send").performClick()
            text(message).assertIsDisplayed()
            tag("chief.replyThread").assertIsDisplayed()
            tag("chief.composer").assertIsFocused()
            tag("chief.message.approval").assertDoesNotExist()
        }
        tag("chief.replyThread").performTouchInput { click(androidx.compose.ui.geometry.Offset(2f, height * .5f)) }
        tag("chief.replyThread").assertDoesNotExist()
        text("Please confirm 1").assertIsDisplayed()
    }

    /** CH-02 glass-menu-close-shape */
    @Test fun glassMenuCloseShapeCanOpenAndDismissMoreMenu() = launch("chief-menu") {
        awaitTag("chief.header")
        text("New Message").assertIsDisplayed()
        pressBack()
        text("New Message").assertDoesNotExist()
        compose.onNodeWithContentDescription("More").performClick()
        text("New Message").assertIsDisplayed()
    }
}
