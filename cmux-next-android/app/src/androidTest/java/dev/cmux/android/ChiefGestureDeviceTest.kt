package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ChiefGestureDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun launch(screen: String = "chief", appearance: String = "light", verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        val agreements = prefs.getStringSet("chief.demo.agreements", null)?.toSet()
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", screen)
            putExtra("appearance", appearance)
        }
        try {
            prefs.edit().remove("chief.demo.agreements").apply()
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitForIdle()
                verify()
            }
        } finally {
            prefs.edit().putString("tab", previous).putStringSet("chief.demo.agreements", agreements).apply()
        }
    }

    @Test fun edgeOpensTeamsAndBubbleGestureReplies() = launch {
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
            .assertIsDisplayed().performTouchInput { swipeRight() }
        ui.onNodeWithContentDescription("Cancel reply").assertIsDisplayed().performClick()
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
        ui.onNodeWithTag("chief.transcript").performTouchInput {
            swipe(Offset(2f, height * .66f), Offset(width * .90f, height * .66f), 300)
        }
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
        ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
    }

    @Test fun drawerOpensOnEmptyTranscriptButEditorKeepsText() = launch("chief-empty") {
        val field = ui.onNodeWithTag("chief.composer", useUnmergedTree = true)
        field.performTextInput("Keep my draft")
        field.performTouchInput { swipeRight() }
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
        field.assertTextContains("Keep my draft")
        ui.onNodeWithTag("chief.transcript").performTouchInput {
            swipe(Offset(width * .18f, height * .60f), Offset(width * .88f, height * .60f), 240)
        }
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
    }

    @Test fun dragJustBelowHeaderScrollsIntoEarlierMessages() = launch("chief-history") {
        val transcript = ui.onNodeWithTag("chief.transcript")
        val header = ui.onNodeWithTag("chief.header").fetchSemanticsNode().boundsInRoot
        val before = transcript.fetchSemanticsNode().boundsInRoot
        ui.onNodeWithText("Message 120").assertIsDisplayed()
        transcript.performTouchInput {
            val y = (header.bottom - before.top + height * .13f).coerceAtMost(height * .55f)
            swipe(Offset(width * .50f, y), Offset(width * .50f, height * .96f), 200)
        }
        ui.onNodeWithContentDescription("Jump to latest").assertIsDisplayed()
        ui.onNodeWithTag("chief.header").assertIsDisplayed()
        ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
    }

    @Test fun loadedTopStopsAtFirstRowAndLatestReturnsToEnd() = launch("chief-history") {
        ui.onNodeWithTag("chief.loadedTop").performClick()
        ui.onNodeWithText("Message 1").assertIsDisplayed()
        ui.onNodeWithText("Message 120").assertDoesNotExist()
        ui.onNodeWithContentDescription("Jump to latest").performClick()
        ui.onNodeWithText("Message 120").assertIsDisplayed()
    }

    @Test fun indicatorTrackEndsAtComposerAndClearsHeader() = launch("chief-history") {
        ui.mainClock.autoAdvance = false
        try {
            ui.onNodeWithTag("chief.transcript").performTouchInput {
                down(Offset(width * .52f, height * .5f))
                moveBy(Offset(0f, height * .25f))
            }
            ui.mainClock.advanceTimeBy(100)
            val track = ui.onNodeWithTag("chief.scrollTrack").fetchSemanticsNode().boundsInRoot
            val controls = ui.onNodeWithTag("chief.controls").fetchSemanticsNode().boundsInRoot
            val header = ui.onNodeWithTag("chief.header").fetchSemanticsNode().boundsInRoot
            assertTrue(track.top >= header.bottom)
            assertTrue(kotlin.math.abs(track.bottom - controls.top) < 2f)
        } finally {
            ui.onNodeWithTag("chief.transcript").performTouchInput { cancel() }
            ui.mainClock.autoAdvance = true
        }
    }

    @Test fun failedSendRendersOnlyItsOwnBadgeAndRetryRemovesIt() = launch("chief-failed") {
        ui.onAllNodesWithText("Not Delivered").assertCountEquals(1)
        ui.onNodeWithText("Try Again").performClick()
        ui.onNodeWithText("Not Delivered").assertDoesNotExist()
        ui.onNodeWithText("Can you try the build again?").assertIsDisplayed()
    }

    @Test fun transcriptScrollsBehindTheFixedHeaderInBothDirections() = launch("chief-history") {
        val list = ui.onNodeWithTag("chief.transcript")
        val heading = ui.onNodeWithTag("chief.header")
        val resting = heading.fetchSemanticsNode().boundsInRoot
        assertTrue(list.fetchSemanticsNode().boundsInRoot.top <= resting.top)
        list.performScrollToIndex(50)
        ui.onNodeWithText("Message 120").assertDoesNotExist()
        assertTrue(heading.fetchSemanticsNode().boundsInRoot == resting)
        assertTrue(list.fetchSemanticsNode().boundsInRoot.top <= resting.top)
        list.performScrollToIndex(0)
        ui.onNodeWithText("Message 120").assertIsDisplayed()
        assertTrue(heading.fetchSemanticsNode().boundsInRoot == resting)
    }

    @Test fun failedReplyRetriesTheSameDraftAndClearsTheBanner() {
        for (mode in listOf("light", "dark")) launch("chief-turn-failed", mode) {
            val prompt = "Failure toast check $mode"
            ui.onNodeWithText("Chief couldn't finish this reply.").assertIsDisplayed()
            ui.onNodeWithText("Chief didn't finish").assertIsDisplayed()
            ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsFocused()
            val banner = ui.onNodeWithTag("chief.failure").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            val header = ui.onNodeWithTag("chief.header").fetchSemanticsNode().boundsInRoot
            val controls = ui.onNodeWithTag("chief.controls").fetchSemanticsNode().boundsInRoot
            assertTrue(banner.top > header.bottom && banner.bottom < controls.top)
            ui.onNodeWithText("Send your last message again.").assertIsDisplayed()
            ui.onNodeWithText(prompt).assertIsDisplayed()
            val composer = ui.onNodeWithTag("chief.composer", useUnmergedTree = true)
            composer.performTextInput("Keep this unsent draft")
            ui.onNodeWithText("Try Again").performClick()
            composer.assertTextContains("Keep this unsent draft")
            ui.onNodeWithText("Chief didn't finish").assertDoesNotExist()
            ui.onNodeWithTag("chief.failure").assertDoesNotExist()
            ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsFocused()
            ui.onAllNodesWithText(prompt).assertCountEquals(2)
        }
    }

    @Test fun emptySideOfAnOutgoingRowRevealsTimesWithoutStartingAReply() = launch {
        val transcript = ui.onNodeWithTag("chief.transcript")
        val bounds = transcript.fetchSemanticsNode().boundsInRoot
        val outgoing = ui.onNodeWithTag("chief.message.thanks", useUnmergedTree = true)
            .fetchSemanticsNode().boundsInRoot
        val y = outgoing.center.y - bounds.top
        val start = (outgoing.left - bounds.left) * .92f
        transcript.performTouchInput {
            down(Offset(start, y))
            moveBy(Offset(-start * .76f, 0f))
        }
        try {
            ui.onNodeWithText("5:55 AM").assertIsDisplayed()
            ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
        } finally {
            transcript.performTouchInput { up() }
        }
        ui.onNodeWithText("5:55 AM").assertDoesNotExist()
    }
}
