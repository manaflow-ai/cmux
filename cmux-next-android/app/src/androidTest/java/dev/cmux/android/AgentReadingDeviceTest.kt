package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentReadingDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private fun list() = compose.onNodeWithTag("agent.transcript")
    private fun composer(name: String) = compose.onNodeWithTag("agent.composer.$name")

    private fun chat(scene: String = "agent-long", verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            putExtra("screen", scene)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntil(20_000) {
                    compose.onAllNodesWithTag("agent.transcript").fetchSemanticsNodes().size == 1
                }
                verify()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }

    private fun menu(action: String) {
        composer("add").performTouchInput { longClick() }
        compose.onNodeWithText(action).performScrollTo().assertIsDisplayed().performClick()
        compose.waitForIdle()
    }

    @Test fun jumpStopsOnVisitedPageAndAnExplicitOlderReadAdvancesIt() = chat {
        menu("Jump to top")
        compose.onNodeWithTag("agent.row.73-frame").assertIsDisplayed()
        compose.onNodeWithTag("agent.row.65-frame").assertDoesNotExist()
        compose.onNodeWithText("Load earlier messages").assertIsDisplayed().performClick()
        compose.onNodeWithContentDescription("Jump to bottom").performClick()
        compose.onNodeWithTag("agent.row.80-report-file").assertIsDisplayed()
        menu("Jump to top")
        compose.onNodeWithTag("agent.row.65-frame").assertIsDisplayed()
        compose.onNodeWithTag("agent.row.57-frame").assertDoesNotExist()
    }

    @Test fun indicatorTrackEndsAtTheComposerBeforeAndAfterDraftGrowth() = chat {
        fun checkTrack(): Float {
            compose.waitForIdle()
            val guide = compose.onNodeWithTag("agent.indicator").assertIsDisplayed().fetchSemanticsNode().boundsInWindow
            val transcript = list().fetchSemanticsNode().boundsInWindow
            val dock = composer("dock").fetchSemanticsNode().boundsInWindow
            assertEquals(transcript.top, guide.top, 1f)
            assertEquals(transcript.bottom, guide.bottom, 1f)
            assertEquals(dock.top, guide.bottom, 1f)
            return guide.height
        }
        val initial = checkTrack()
        composer("collapsed").performClick()
        composer("field").performTextInput("One\nTwo\nThree\nFour")
        val resized = checkTrack()
        assertTrue(resized in 1f..initial && resized < initial)
    }

    @Test fun thumbSeeksBothWaysWithoutOpeningAnotherWorkspaceTab() = chat {
        val thumb = compose.onNodeWithTag("agent.indicator")
        thumb.performTouchInput { swipeUp(startY = bottom - 2f, endY = top + 2f) }
        compose.onNodeWithContentDescription("Jump to bottom").assertIsDisplayed()
        list().assertIsDisplayed()
        thumb.performTouchInput { swipeDown(startY = top + 2f, endY = bottom - 2f) }
        compose.onNodeWithTag("agent.row.80-report-file").assertIsDisplayed()
        compose.onNodeWithContentDescription("Jump to bottom").assertDoesNotExist()
    }

    @Test fun questionChoiceThenMultipleSelectionsRenderAnOrderedSummary() = chat("agent") {
        // WebRTC also occurs in the Markdown comparison table above the question.
        fun choose(label: String) {
            val choice = hasText(label) and hasClickAction() and
                hasAnyAncestor(hasTestTag("agent.row.question"))
            compose.waitUntil(10_000) { compose.onAllNodes(choice).fetchSemanticsNodes().size == 1 }
            compose.onNode(choice).performScrollTo().assertIsDisplayed().performClick()
        }
        choose("WebRTC")
        choose("Debug menu only")
        choose("Settings → Connection")
        choose("Submit")
        compose.waitUntil(15_000) {
            compose.onAllNodesWithText("Settings → Connection, Debug menu only", substring = true)
                .fetchSemanticsNodes().isNotEmpty()
        }
    }

    @Test fun dismissalDoesNotApproveAnOpenPermission() = chat("agent-permission") {
        compose.onNodeWithText("Deny").performScrollTo().performClick()
        list().performScrollToNode(hasText("Denied"))
        compose.onNodeWithText("Denied").assertIsDisplayed()
        compose.onNodeWithText("Allowed once").assertDoesNotExist()
    }
}
