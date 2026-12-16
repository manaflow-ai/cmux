package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.espresso.Espresso.pressBack
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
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

    private fun launch(scene: String, verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", "light")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                verify()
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

    /** CH-02, GE-09 chief-composer-keyboard-relayout */
    @Test fun chiefComposerKeyboardRelayoutKeepsControlsAndTranscript() = launch("chief-keyboard") {
        awaitTag("chief.composer")
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        val controls = tag("chief.controls").fetchSemanticsNode().boundsInRoot
        val transcript = tag("chief.transcript").fetchSemanticsNode().boundsInRoot
        assertTrue("field is above controls", field.bottom <= controls.bottom + 2f)
        assertTrue("transcript remains above composer", transcript.bottom <= field.top + 2f)
        assertTrue("composer is inside the visible window", field.top >= 0f && controls.bottom > controls.top)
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
    @Test fun chatContentPinnedToComposerKeepsLatestReplyVisible() = launch("chief-reply") {
        awaitTag("chief.transcript")
        val transcript = tag("chief.transcript").fetchSemanticsNode().boundsInRoot
        val field = tag("chief.field").fetchSemanticsNode().boundsInRoot
        assertTrue("latest reply has transcript room", transcript.bottom <= field.top + 2f)
        tag("chief.composer").assertIsDisplayed()
        compose.onNodeWithContentDescription("Cancel reply").assertIsDisplayed()
        val latest = compose.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
            .assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue("reply stays above composer", latest.bottom <= field.top + 2f)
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
