package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentChatHeaderDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val header = hasTestTag("agent.standalone.header")
    private val title get() = ui.onNodeWithTag("agent.header.title")
    private val more get() = ui.onNode(hasContentDescription("More") and hasAnyAncestor(header))

    private fun launch(scene: String, theme: String, checkChat: () -> Unit) {
        check(BuildConfig.DEBUG)
        val window = app.resources.configuration
        assumeFalse(WorkspaceLayout(window.screenWidthDp, window.screenHeightDp, null, false).wide)
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val saved = prefs.all
        val team = "agent-header-${UUID.randomUUID()}"
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        try {
            prefs.edit().putString("activeTeam", team).remove("agent.harness")
                .remove("demo.embedAgentInWorkspace").remove("demo.agentChats.stopped").apply()
            ActivityScenario.launch<MainActivity>(intent).use {
                if (scene == "feed") {
                    ui.waitUntilAtLeastOneExists(hasTestTag("feed.row.f-question"), 12_000)
                    ui.onNodeWithTag("feed.row.f-question").performClick()
                }
                ui.waitUntilAtLeastOneExists(header, 12_000)
                checkChat()
            }
        } finally {
            val restore = prefs.edit()
            for (key in listOf("activeTeam", "tab", "agent.harness", "demo.embedAgentInWorkspace", "demo.agentChats.stopped")) {
                when (val value = saved[key]) {
                    is String -> restore.putString(key, value)
                    is Boolean -> restore.putBoolean(key, value)
                    is Set<*> -> restore.putStringSet(key, value.filterIsInstance<String>().toSet())
                    else -> restore.remove(key)
                }
            }
            prefs.all.keys.filter { it.startsWith("feed.$team.") }.forEach { restore.remove(it) }
            // Restore the index and entries even if the display sheet test failed before reset.
            prefs.all.keys.filter { it.startsWith("agent.display.") }.forEach { restore.remove(it) }
            saved.filterKeys { it.startsWith("agent.display.") }.forEach { (key, value) ->
                if (value is String) restore.putString(key, value)
            }
            restore.apply()
        }
    }

    @Test fun displayPreferencesSeparateChatsAndEvictOldestOverrides() {
        val name = "agent-display-test-${UUID.randomUUID()}"
        val prefs = app.getSharedPreferences(name, Context.MODE_PRIVATE)
        try {
            val store = AgentDisplayStore(prefs)
            val first = questionOwner("one", "mac", "chat")
            val second = questionOwner("two", "mac", "chat")
            val adjusted = AgentDisplaySettings(19f / 17f, false)
            store.write(first, adjusted)
            assertEquals(adjusted, store.read(first))
            assertEquals(AgentDisplaySettings(), store.read(second))
            repeat(300) { store.write(questionOwner("one", "mac", "chat-$it"), adjusted) }
            assertEquals(AgentDisplaySettings(), store.read(first))
            assertEquals(301, prefs.all.size)
            assertTrue(prefs.all.keys.none { it.contains("chat-") })
            store.write(questionOwner("one", "mac", "chat-299"), AgentDisplaySettings())
            assertEquals(300, prefs.all.size)
        } finally {
            app.deleteSharedPreferences(name)
        }
    }

    @Test fun pushedChatsShowTitleAndStatusInBothThemes() {
        for (theme in listOf("dark", "light")) {
            for (scene in listOf("agent", "agent-incoming", "agent-markdown")) launch(scene, theme) {
                val strip = ui.onNode(header).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
                val summary = title.assertIsDisplayed().assertTextContains("Refactor transport layer")
                    .assertTextContains("Claude · cmux").fetchSemanticsNode()
                assertEquals(strip.center.x, summary.boundsInRoot.center.x, 2f)
                assertEquals(if (scene == "agent") "Waiting for input" else "Idle",
                    summary.config[SemanticsProperties.StateDescription])
                ui.onNodeWithTag("workspace.tabs.toolbar").assertDoesNotExist()
                ui.onNodeWithContentDescription("Back to Workspaces").assertIsDisplayed()
                more.performClick()
                ui.onNodeWithText("Files and Artifacts").assertIsDisplayed()
                ui.onNodeWithText("Share Transcript").assertIsEnabled()
                val stop = ui.onNodeWithText("Stop Agent")
                if (scene == "agent") stop.assertIsEnabled() else stop.assertIsNotEnabled()
            }
        }
    }

    @Test fun pushedHistoryReviewReturnsToTheSameConversation() = launch("agent-markdown", "light") {
        title.performClick()
        ui.onNodeWithText("Agent Edits").assertIsEnabled().performClick()
        ui.onNodeWithText("Changes").assertIsDisplayed()
        ui.onNodeWithText("transport-report.html", substring = true).assertIsDisplayed()
        ui.onNodeWithContentDescription("Back").performClick()
        title.assertIsDisplayed()
        ui.onNodeWithTag("agent.row.report-file").assertIsDisplayed()
    }

    @Test fun pushedChatUsesTheSameJumpBarAndDisplaySheet() = launch("agent-markdown", "dark") {
        title.performClick()
        ui.onNodeWithText("Jump to Turn…").performScrollTo().performClick()
        ui.onNodeWithContentDescription("Previous Turn").assertIsDisplayed().performClick()
        ui.onNodeWithContentDescription("Bookmarked prompts only").performClick()
        ui.onNodeWithText("Done").performClick()
        title.performClick()
        ui.onNodeWithText("Text and Width…").performScrollTo().performClick()
        ui.onNodeWithContentDescription("Zoom In").performScrollTo().performClick()
        ui.onNodeWithText("Actual Size").performScrollTo().assertIsEnabled().performClick()
        ui.onNodeWithText("Done").performClick()
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }

    @Test fun feedChatReturnsToTimelineWithoutOpeningWorkspaces() = launch("feed", "dark") {
        val back = ui.onNodeWithContentDescription("Back to Feed").assertIsDisplayed()
        assertTrue(back.fetchSemanticsNode().boundsInRoot.right <= title.fetchSemanticsNode().boundsInRoot.left)
        back.performClick()
        ui.waitUntilAtLeastOneExists(hasTestTag("feed.row.f-question"), 8_000)
        ui.onNode(header).assertDoesNotExist()
        ui.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
    }
}
