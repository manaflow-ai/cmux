package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Exercise the complete debug workspace. Never open a live agent or write to a paired Mac. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentDirectoryDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    private fun launch(
        scene: String, theme: String, embedded: Boolean = false,
        verify: (ActivityScenario<MainActivity>) -> Unit,
    ) {
        check(BuildConfig.DEBUG)
        val keys = listOf("tab", "agent.model", "agent.harness", "agent.mode", "agent.effort")
        val previous = keys.associateWith { prefs.getString(it, null) }
        val archived = prefs.getStringSet("demo.agentChats.archived", null)?.toSet()
        val stopped = prefs.getStringSet("demo.agentChats.stopped", null)?.toSet()
        val embedding = "demo.embedAgentInWorkspace"
        val priorEmbedding = prefs.all[embedding] as? Boolean
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        try {
            // The directory scenes exercise the pushed header. Workspace
            // preview tests use the same scenes with the embedded toolbar.
            val edit = prefs.edit().remove("demo.agentChats.archived").remove("demo.agentChats.stopped")
                .putBoolean(embedding, embedded)
            keys.forEach { edit.remove(it) }
            edit.apply()
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitUntil(20_000) {
                    if (scene.startsWith("agent-list")) {
                        (embedded || ui.onNodeWithTag("agentChats.header").isDisplayed()) &&
                            ui.onNodeWithTag("agentChats.search").isDisplayed() &&
                            ui.onNodeWithTag("agentChats.row.agent").isDisplayed()
                    } else ui.onNodeWithTag("agent.composer.card").isDisplayed()
                }
                verify(it)
            }
        } finally {
            val edit = prefs.edit().putStringSet("demo.agentChats.archived", archived)
                .putStringSet("demo.agentChats.stopped", stopped)
            if (priorEmbedding == null) edit.remove(embedding) else edit.putBoolean(embedding, priorEmbedding)
            previous.forEach { (key, value) -> edit.putString(key, value) }
            edit.apply()
        }
    }

    private fun openFilter() {
        ui.onAllNodesWithContentDescription("Filter").assertCountEquals(1)
        ui.onNodeWithTag("agentChats.filter").assertIsDisplayed().assertHasClickAction()
        ui.onNodeWithContentDescription("Filter").performClick()
        ui.onNodeWithTag("agentChats.stopAll").assertIsDisplayed()
    }

    @Test fun pushedFilterKeepsTheTitleCenteredAndSearchAcrossScopes() {
        for (theme in listOf("light", "dark")) launch("agent-list", theme) {
            val header = ui.onNodeWithTag("agentChats.header").fetchSemanticsNode().boundsInRoot
            val title = ui.onNodeWithText("Agent Chats").fetchSemanticsNode().boundsInRoot
            assertEquals(header.center.x, title.center.x, 1f)
            ui.onNodeWithContentDescription("New chat").assertDoesNotExist()
            ui.onNodeWithContentDescription("Back").assertDoesNotExist()
            ui.onNodeWithTag("agentChats.row.agent").performTouchInput { longClick() }
            // Each row also has a swipe action labelled Archive.
            val archive = hasText("Archive") and hasAnyAncestor(isPopup())
            ui.waitUntilExactlyOneExists(archive, 5_000)
            ui.onNode(archive).performClick()
            ui.onNodeWithTag("agentChats.row.agent").assertDoesNotExist()
            ui.onNodeWithContentDescription("Search chats").performTextInput("Refactor")
            ui.onNodeWithText("No Results").assertIsDisplayed()
            openFilter()
            ui.onNodeWithText("Chats").assertIsSelected()
            // The archived chat is the only active agent on this page.
            ui.onNodeWithTag("agentChats.stopAll").assertIsNotEnabled()
            ui.onNodeWithText("Archived").assertIsNotSelected().performClick()
            ui.onNodeWithText("Archived Chats").assertIsDisplayed()
            ui.onNodeWithContentDescription("Search chats").assertTextContains("Refactor")
            ui.onNodeWithTag("agentChats.row.agent").assertIsDisplayed()
            openFilter()
            ui.onNodeWithText("Archived").assertIsSelected()
            ui.onNodeWithText("Chats").assertIsNotSelected().performClick()
            ui.onNodeWithText("Agent Chats").assertIsDisplayed()
            ui.onNodeWithText("No Results").assertIsDisplayed()
            ui.onNodeWithContentDescription("Clear search").performClick()
            ui.onNodeWithTag("agentChats.row.agent-tools").assertIsDisplayed()
        }
    }

    @Test fun stopAllConfirmsActiveChatsOutsideTheVisibleScopeAndKeepsTheirHistory() {
        for (theme in listOf("light", "dark")) launch("agent-list", theme) {
            openFilter()
            ui.onNodeWithText("Archived").performClick()
            ui.onNodeWithText("No Archived Chats").assertIsDisplayed()
            openFilter()
            ui.onNodeWithTag("agentChats.stopAll").assertIsEnabled().performClick()
            ui.onNodeWithText("Stop 1 agent on Mac Studio?").assertIsDisplayed()
            ui.onNodeWithText("Each agent stops its current turn. Its chat stays.").assertIsDisplayed()
            ui.onNodeWithText("Cancel").performClick()
            assertTrue(prefs.getStringSet("demo.agentChats.stopped", null).isNullOrEmpty())
            ui.onNodeWithText("Show Older Chats").performScrollTo().performClick()
            openFilter()
            ui.onNodeWithTag("agentChats.stopAll").assertIsEnabled().performClick()
            ui.onNodeWithText("Stop 2 agents on Mac Studio?").assertIsDisplayed()
            ui.onNode(hasText("Stop All Agents") and hasAnyAncestor(isDialog())).performClick()
            ui.onNodeWithText("Stopped 2 agents.").assertIsDisplayed()
            ui.onNodeWithText("OK").performClick()
            assertEquals(setOf("agent", "agent-permission"), prefs.getStringSet("demo.agentChats.stopped", null))
            openFilter()
            ui.onNodeWithTag("agentChats.stopAll").assertIsNotEnabled()
            ui.onNodeWithText("Chats").performClick()
            ui.onNodeWithTag("agentChats.row.agent").assertIsDisplayed()
            ui.onNodeWithTag("agentChats.row.agent-tools").assertIsDisplayed()
        }
    }

    @Test fun embeddedDirectoryKeepsOneFilterAndTheCreateButton() {
        launch("agent-list", "dark", embedded = true) {
            ui.onNodeWithTag("agentChats.header").assertDoesNotExist()
            ui.onNodeWithContentDescription("New chat").assertIsDisplayed()
            openFilter()
            ui.onNodeWithText("Chats").assertIsSelected()
            ui.onNodeWithText("Archived").performClick()
            ui.onNodeWithText("No Archived Chats").assertIsDisplayed()
        }
    }

    private fun checkHeader(status: String?) {
        ui.onNodeWithTag("agentChats.header").assertIsDisplayed()
        val search = ui.onNodeWithTag("agentChats.search").getUnclippedBoundsInRoot()
        val first = ui.onNodeWithTag("agentChats.row.agent").assertIsDisplayed()
        val top = first.getUnclippedBoundsInRoot().top
        if (status != null) {
            val line = ui.onNodeWithTag("agentChats.$status").assertIsDisplayed().getUnclippedBoundsInRoot()
            assertTrue(line.top - search.bottom in 0.dp..36.dp)
            assertTrue(top - line.bottom in 0.dp..48.dp)
        } else {
            ui.onNodeWithText("Updating…").assertDoesNotExist()
            assertTrue(top - search.bottom in 0.dp..48.dp)
        }
        // Both corners must reveal the page background at the top but the row below the radius.
        val image = first.captureToImage().toPixelMap()
        val inset = with(ui.density) { 3.dp.roundToPx() }
        val y = with(ui.density) { 1.dp.roundToPx() }
        val surface = image[image.width / 2, y]
        for (x in listOf(inset, image.width - 1 - inset)) {
            assertNotEquals(surface, image[x, y])
            assertEquals(surface, image[x, image.height / 2])
        }
    }

    @Test fun statusLineBelowSearchKeepsRoundedRows() {
        val cases = listOf(
            "agent-list" to null,
            "agent-list-refreshing" to "updating",
            "agent-list-reconnecting" to "reconnecting",
            "agent-list-offline" to "stale",
        )
        for (theme in listOf("light", "dark")) for ((scene, status) in cases) launch(scene, theme) {
            if (status == "updating") {
                ui.mainClock.advanceTimeBy(8_500)
                ui.onNodeWithText("Updating…").assertDoesNotExist()
                ui.mainClock.advanceTimeBy(1_600)
                ui.onNodeWithText("Updating…").assertIsDisplayed()
            }
            if (status == "stale") ui.onNodeWithText("Showing chats from earlier.", substring = true).assertIsDisplayed()
            if (status == "reconnecting") ui.onNodeWithText("Reconnecting to your Mac…").assertIsDisplayed()
            checkHeader(status)
            ui.onNodeWithContentDescription("Search chats").performTextInput("Refactor")
            ui.onNodeWithText("Review the dialer").assertDoesNotExist()
            checkHeader(status)
        }
    }

    private fun openPicker() {
        if (ui.onAllNodesWithTag("agent.composer.collapsed").fetchSemanticsNodes().isNotEmpty()) {
            ui.onNodeWithTag("agent.composer.collapsed").performClick()
        }
        ui.onNodeWithTag("agent.composer.model").assertIsDisplayed().performClick()
        ui.onNodeWithText("Agent settings").assertIsDisplayed()
    }

    private fun sendFirstPrompt() {
        ui.onNodeWithTag("agent.composer.field").performTextInput("Check the layout")
        ui.onNodeWithTag("agent.composer.primary").assertIsDisplayed().performClick()
        ui.waitUntil(10_000) { ui.onNodeWithTag("agent.transcript").isDisplayed() }
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }

    private fun choice(label: String): SemanticsNodeInteraction {
        val match = hasText(label) and hasAnyAncestor(isDialog())
        if (ui.onAllNodes(match).fetchSemanticsNodes().isEmpty()) {
            ui.onNode(hasScrollToIndexAction() and hasAnyAncestor(isDialog())).performScrollToNode(hasText(label))
        }
        return ui.onNode(match).performScrollTo().assertIsDisplayed()
    }

    @Test fun emptyHistoryShowsThePromptOnlyAfterTheSessionHasLoaded() {
        launch("agent-empty", "dark") {
            ui.onNodeWithText("What should Claude do?").assertIsDisplayed()
            ui.onNodeWithTag("agent.transcript").assertDoesNotExist()
        }
        launch("agent-loading", "dark") {
            ui.onNodeWithTag("agentChat.emptyState").assertDoesNotExist()
            ui.onNodeWithText("Loading chat…").assertIsDisplayed()
        }
    }

    @Test fun unstartedTabOpensWithoutVerticalShiftOnColdAndWarmFrames() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        for (theme in listOf("light", "dark")) {
            val positions = mutableListOf<Float>()
            AgentPromptProbe.centerInWindow = { y -> positions.add(y) }
            try {
                launch("agent-new", theme) { scenario ->
                    fun present(route: String) {
                        scenario.onActivity { activity ->
                            val intent = Intent(app, MainActivity::class.java)
                                .putExtra("screen", route).putExtra("appearance", theme)
                            activity.intent = intent
                            instrumentation.callActivityOnNewIntent(activity, intent)
                        }
                    }
                    fun verifyFrames() {
                        ui.onNodeWithText("What should Claude do?").assertIsDisplayed()
                        ui.onNodeWithTag("agent.composer.field").assertIsDisplayed()
                        ui.onNodeWithTag("agent.transcript").assertDoesNotExist()
                        ui.onNodeWithText("hasn't started", substring = true).assertDoesNotExist()
                        // Force another draw at rest. The observer was already installed
                        // before launch, so no transient frame is lost to waitForIdle.
                        scenario.onActivity { it.window.decorView.invalidate() }
                        ui.waitForIdle()
                        val frames = ui.runOnIdle { positions.toList() }
                        assertTrue("The prompt must have drawn", frames.isNotEmpty())
                        val rest = frames.last()
                        assertTrue("The prompt must stay centered throughout the open",
                            frames.all { kotlin.math.abs(it - rest) <= ui.density.density })
                    }
                    verifyFrames()
                    present("workspaces")
                    ui.waitUntil(20_000) { ui.onAllNodesWithTag("agentChat.emptyState").fetchSemanticsNodes().isEmpty() }
                    ui.runOnIdle { positions.clear() }
                    present("agent-new")
                    ui.waitUntil(20_000) { ui.onAllNodesWithTag("agentChat.emptyState").fetchSemanticsNodes().isNotEmpty() }
                    verifyFrames()
                }
            } finally {
                AgentPromptProbe.centerInWindow = null
            }
        }
    }

    @Test fun emptyTabAppliesModelModeAndEffortBeforeSend() {
        for (theme in listOf("light", "dark")) launch("agent-new", theme) {
            ui.onNodeWithTag("agent.transcript").assertDoesNotExist()
            openPicker()
            ui.onNodeWithText("Fork Conversation…").assertDoesNotExist()
            ui.onNodeWithText("Claude Code").assertIsSelected()
            choice("Opus 5.5").assertIsSelected()
            choice("Sonnet 5.5").performClick()
            choice("Low").performClick()
            choice("Plan").performClick()
            ui.onNodeWithText("Done").performClick()
            ui.onNodeWithTag("agent.composer.model").assertTextContains("claude-sonnet-5-5")
            sendFirstPrompt()
            openPicker()
            for (label in listOf("Sonnet 5.5", "Low", "Plan")) choice(label).assertIsSelected()
        }
    }

    @Test fun switchHarnessAndForkFromStartedChat() {
        for (theme in listOf("light", "dark")) launch("agent-new", theme) {
            openPicker()
            choice("Codex").performClick()
            choice("GPT-6 Astra").assertIsSelected()
            choice("Ask").performClick()
            ui.onNodeWithText("Done").performClick()
            ui.onNodeWithTag("agent.composer.model").assertTextContains("gpt-6-astra")
            sendFirstPrompt()
            openPicker()
            ui.onNodeWithText("Codex").assertIsSelected()
            val fork = ui.onNodeWithText("Fork Conversation…").assertIsDisplayed()
            assertTrue(fork.getUnclippedBoundsInRoot().bottom <=
                ui.onNodeWithText("Claude Code").getUnclippedBoundsInRoot().top)
            fork.performClick()
            ui.onNodeWithTag("agent.forked").assertIsDisplayed().assertTextContains("Chat forked")
            ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
            openPicker()
            ui.onNodeWithText("Codex").assertIsSelected()
            choice("GPT-6 Astra").assertIsSelected()
            choice("Ask").assertIsSelected()
            choice("Claude Code").performClick()
            choice("Sonnet 5.5").performClick()
            ui.onNodeWithText("Done").performClick()
            ui.onNodeWithText("What should Claude do?").assertIsDisplayed()
            ui.onNodeWithTag("agent.composer.model").assertTextContains("claude-sonnet-5-5")
            ui.onNodeWithTag("agent.transcript").assertDoesNotExist()
        }
    }
}
