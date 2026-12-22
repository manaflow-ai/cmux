package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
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

    private fun launch(
        screen: String = "chief", appearance: String = "light", consent: Boolean = false,
        verify: () -> Unit,
    ) {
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
            prefs.edit().apply {
                if (consent) putStringSet("chief.demo.agreements", emptySet())
                else remove("chief.demo.agreements")
            }.apply()
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitForIdle()
                verify()
            }
        } finally {
            prefs.edit().putString("tab", previous).putStringSet("chief.demo.agreements", agreements).apply()
        }
    }

    @Test fun drawerWinsEvenOverTheLeadingEdgeOfAnIncomingMessage() = launch {
        // The text bubble starts at 16 dp. swipeRight() starts exactly on
        // that edge, inside TeamDrawerSwipe's 20-point priority strip.
        val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
        val left = bubble.fetchSemanticsNode().boundsInRoot.left -
            ui.onNodeWithTag("chief.transcript").fetchSemanticsNode().boundsInRoot.left
        bubble.assertIsDisplayed().performTouchInput {
            assertTrue(left in 0f..20.dp.toPx())
            swipeRight()
        }
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
        androidx.test.espresso.Espresso.pressBack()
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
        bubble.assertIsDisplayed()
        ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
    }

    @Test fun edgeOpensTeamsAndBubbleGestureReplies() = launch {
        // Start inside the incoming reply area (28 points into the bubble).
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
            .assertIsDisplayed().performTouchInput { swipeRight(startX = 32.dp.toPx()) }
        ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsFocused()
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
        field.assertIsFocused()
        ui.onNodeWithTag("chief.transcript").performTouchInput {
            swipe(Offset(width * .18f, height * .60f), Offset(width * .88f, height * .60f), 240)
        }
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
    }

    @Test fun reversingATimestampPullOnABubbleNeverTurnsItIntoAReply() = launch {
        val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
        bubble.performTouchInput {
            down(center)
            moveBy(Offset(-88.dp.toPx(), 0f))
        }
        try {
            ui.onNodeWithText("5:55 AM").assertIsDisplayed()
            // The first leftward direction owns this touch. A reversal on
            // the same finger must never re-enter reply recognition.
            ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
            bubble.performTouchInput { moveBy(Offset(160.dp.toPx(), 0f)) }
        } finally {
            bubble.performTouchInput { up() }
        }
        ui.onNodeWithText("5:55 AM").assertDoesNotExist()
        ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
    }

    @Test fun cancelledReplyRestoresTheBubbleWithoutOpeningTeams() = launch {
        val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
        val rest = bubble.fetchSemanticsNode().boundsInRoot
        bubble.performTouchInput {
            down(center)
            moveBy(Offset(82.dp.toPx(), 0f))
        }
        try {
            assertTrue(bubble.fetchSemanticsNode().boundsInRoot.left > rest.left)
        } finally {
            bubble.performTouchInput { cancel() }
        }
        assertTrue(bubble.fetchSemanticsNode().boundsInRoot == rest)
        ui.onNodeWithContentDescription("Cancel reply").assertDoesNotExist()
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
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

    @Test fun messageActionsHideChiefReactionsInBothGesturePaths() {
        for (appearance in listOf("light", "dark")) launch(appearance = appearance) {
            val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
            bubble.performTouchInput { longClick() }
            ui.onNodeWithContentDescription("Reply to message").assertIsDisplayed()
            ui.onNodeWithContentDescription("Copy message").assertIsDisplayed()
            ui.onAllNodesWithText("Tapback").assertCountEquals(0)
            for (glyph in listOf("❤️", "👍", "👎", "😂", "‼️", "❓")) {
                ui.onNodeWithContentDescription("Tapback $glyph").assertDoesNotExist()
            }
            androidx.test.espresso.Espresso.pressBack()
            ui.onNodeWithTag("chief.messageActions").assertDoesNotExist()
            bubble.performTouchInput { doubleClick() }
            ui.onNodeWithTag("chief.messageActions").assertDoesNotExist()
            ui.onAllNodesWithText("❤️").assertCountEquals(0)
            ui.onNodeWithContentDescription("Reaction", substring = true).assertDoesNotExist()
        }
    }

    @Test fun selectKeepsTheMessageAndOffersReplyWithSelection() = launch {
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).performTouchInput { longClick() }
        ui.onNodeWithText("Select").performScrollTo().performClick()
        ui.onNodeWithTag("chief.selectedText").assertIsDisplayed()
        ui.onNodeWithText("Reply with Selection").assertIsEnabled().performClick()
        ui.onNodeWithTag("chief.messageActions").assertDoesNotExist()
        ui.onNodeWithContentDescription("Cancel reply").assertIsDisplayed()
    }

    @Test fun editOfARecentSentMessageUpdatesOnlyThatBubble() = launch {
        val sent = ui.onNodeWithTag("chief.message.thanks", useUnmergedTree = true)
        sent.performTouchInput { longClick() }
        ui.onNodeWithText("Undo Send").assertExists()
        ui.onNodeWithText("Edit").performScrollTo().performClick()
        ui.onNodeWithTag("chief.editText").performTextReplacement("Thank you for the update")
        ui.onNodeWithContentDescription("Save edit").performClick()
        sent.assert(hasContentDescription("Thank you for the update", substring = true))
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).assertIsDisplayed()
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

    @Test fun failedReplyRetriesInlineAndKeepsTheComposerDraft() {
        for (mode in listOf("light", "dark")) launch("chief-turn-failed", mode) {
            val prompt = "Failure retry check $mode"
            ui.onNodeWithText("Chief couldn't finish this reply.").assertIsDisplayed()
            ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsFocused()
            // iOS keeps failed replies inline with the row retry action and does not show a floating failure toast.
            ui.onNodeWithTag("chief.failure").assertDoesNotExist()
            ui.onNodeWithText(prompt).assertIsDisplayed()
            ui.onNodeWithTag("chief.retry.failed-reply", useUnmergedTree = true).assertIsDisplayed()
            val composer = ui.onNodeWithTag("chief.composer", useUnmergedTree = true)
            composer.performTextInput("Keep this unsent draft")
            ui.onNodeWithText("Try Again").performClick()
            composer.assertTextContains("Keep this unsent draft")
            ui.onNodeWithTag("chief.failure").assertDoesNotExist()
            ui.onNodeWithTag("chief.retry.failed-reply", useUnmergedTree = true).assertDoesNotExist()
            ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsFocused()
            ui.onAllNodesWithText(prompt).assertCountEquals(2)
            ui.waitUntil(5_000) {
                ui.onAllNodesWithTag("chief.receipt", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
            }
            ui.onNodeWithTag("chief.receipt", useUnmergedTree = true).assertIsDisplayed()
            ui.waitUntil(5_000) {
                ui.onAllNodesWithTag("chief.typing", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() &&
                    ui.onNodeWithTag("chief.typing", useUnmergedTree = true).isDisplayed()
            }
            ui.onNodeWithTag("chief.typing", useUnmergedTree = true).assertIsDisplayed()
            ui.waitUntil(5_000) {
                ui.onNodeWithText("Got it. I’ll take care of that.").isDisplayed()
            }
            ui.onNodeWithTag("chief.typing", useUnmergedTree = true).assertDoesNotExist()
            composer.assertTextContains("Keep this unsent draft")
        }
    }

    @Test fun failedReplyRetryRequiresConsentWithoutLosingDraft() = launch("chief-turn-failed", consent = true) {
        val composer = ui.onNodeWithTag("chief.composer", useUnmergedTree = true)
        composer.performTextInput("Keep this unsent draft")
        ui.onNodeWithTag("chief.retry.failed-reply", useUnmergedTree = true).performClick()
        ui.onNodeWithText("Chief Uses AI").assertIsDisplayed()
        composer.assertTextContains("Keep this unsent draft")
        ui.onNodeWithTag("chief.consent.agree").assertIsEnabled().performClick()
        ui.onNodeWithTag("chief.retry.failed-reply", useUnmergedTree = true).assertDoesNotExist()
        composer.assertTextContains("Keep this unsent draft")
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
