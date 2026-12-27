package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentTurnPresentationDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun chat(scene: String, body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val tab = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                ui.waitUntil(15_000) { ui.onAllNodesWithTag("agent.transcript").fetchSemanticsNodes().isNotEmpty() }
                body(scenario)
            }
        } finally {
            prefs.edit().putString("tab", tab).apply()
        }
    }

    @Test fun outgoingPromptsUseAnIntrinsicTrailingBubbleWithABoundedWidth() = chat("agent") { scenario ->
        scenario.onActivity { activity ->
            val appearance = MacAppearanceThemeStore(MacAppearanceCache(activity.cacheDir.resolve("test-agent-bubble")))
            activity.setContent {
                CompositionLocalProvider(LocalMacAppearance provides appearance) {
                    MaterialTheme {
                        Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                            Column {
                                for ((id, text) in listOf("short" to "OK", "long" to "long words ".repeat(20))) {
                                    AgentMessage(AgentRow(id, AgentRowKind.PROMPT, text), "", false, null, {}, {})
                                }
                            }
                        }
                    }
                }
            }
        }
        val widths = listOf("short", "long").map { id ->
            val parent = hasTestTag("agent.row.$id")
            val row = ui.onNode(parent).fetchSemanticsNode().boundsInRoot
            val bubble = ui.onNode(hasTestTag("agent.prompt.bubble") and hasAnyAncestor(parent),
                useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
            val cap = with(ui.density) { 560.dp.toPx() }
            assertEquals(row.right, bubble.right, 1f)
            assertTrue(bubble.width <= minOf(row.width * .8f, cap) + 1f)
            bubble.width
        }
        assertTrue(widths.first() < widths.last())
    }

    @Test fun multiFileCardOffersTheWholeSetAndEachFileAtLargeText() = chat("agent") { scenario ->
        val files = listOf(
            AgentRow("a", AgentRowKind.EDIT, "src/A.kt", inserted = 3, removed = 1),
            AgentRow("b", AgentRowKind.EDIT, "test/B.kt", inserted = 2, removed = 5),
        )
        var selected: AgentRow? = null
        var reviewed = false
        scenario.onActivity { activity ->
            activity.setContent {
                val scale = LocalDensity.current.density
                CompositionLocalProvider(LocalDensity provides Density(scale, 1.6f)) {
                    MaterialTheme {
                        Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                            AgentMessage(files.last(), "", false, null,
                                act = { reviewed = it == AgentAction.REVIEW }, answer = {},
                                editedFiles = files, openEdit = { selected = it })
                        }
                    }
                }
            }
        }
        ui.onNodeWithText("2 files changed").assertIsDisplayed()
        ui.onNodeWithContentDescription("5 additions, 6 deletions", useUnmergedTree = true).assertIsDisplayed()
        ui.onNodeWithTag("agent.edit.review").performClick()
        ui.onNodeWithText("B.kt").performClick()
        ui.runOnIdle {
            assertTrue(reviewed)
            assertEquals(files.last(), selected)
        }
    }

    @Test fun latestRetryResendsWithoutReplacingDraftAndDisappearsWhileWaiting() = chat("agent-markdown") {
        ui.onNodeWithTag("agent.composer.collapsed").performClick()
        ui.onNodeWithTag("agent.composer.field").performTextInput("Unsent draft")
        ui.onNodeWithTag("agent.answer.retry").assertIsDisplayed().performClick()
        ui.waitUntil(10_000) { ui.onAllNodesWithText("Allow once").fetchSemanticsNodes().isNotEmpty() }
        ui.onNodeWithTag("agent.composer.field").assertTextContains("Unsent draft")
        ui.onNodeWithTag("agent.answer.retry").assertDoesNotExist()
        val prompt = hasTestTag("agent.row.demo-0")
        ui.onNodeWithTag("agent.transcript").performScrollToNode(prompt)
        ui.onNode(prompt).assertIsDisplayed()
        ui.onNode(hasText("Compare the two transports.") and hasAnyAncestor(prompt)).assertExists()
    }

    @Test fun pendingQuestionDoesNotExposeThePreviousTurnsRetry() = chat("agent") {
        ui.onNodeWithTag("agent.transcript").performScrollToNode(hasTestTag("agent.row.report-file"))
        ui.onNodeWithText("41.0s").assertIsDisplayed()
        ui.onNodeWithTag("agent.answer.retry").assertDoesNotExist()
    }
}
