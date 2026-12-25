package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Keep an actual menu presented while its caller receives twenty independent updates. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class MenusHoldStillRowsDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val revision = mutableIntStateOf(0)

    private fun show(content: @Composable (Int) -> Unit, exercise: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "agent-markdown")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { host ->
                host.onActivity { activity ->
                    activity.setContent { MaterialTheme { content(revision.intValue) } }
                }
                ui.waitForIdle()
                exercise()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }

    private fun keepStill(item: SemanticsNodeInteraction, update: (Int) -> Unit = {}) {
        val before = item.assertIsDisplayed().fetchSemanticsNode()
        val id = before.id
        val position = before.boundsInWindow
        repeat(20) {
            ui.runOnIdle {
                revision.intValue++
                update(revision.intValue)
            }
            val after = item.assertIsDisplayed().fetchSemanticsNode()
            assertEquals(id, after.id)
            assertEquals(position, after.boundsInWindow)
        }
    }

    @Test fun chatMoreKeepsPinInPlaceAndTapsTheLatestHandler() {
        var chosen = ""
        show({ tick ->
            val row = AgentRow("answer", AgentRowKind.RESPONSE, "Answer $tick")
            AgentMenu(row, bookmarked = tick > 0, hasPrompt = true, canMark = true, dismiss = {}) {
                chosen = "$it $tick"
            }
        }) {
            val pin = ui.onNodeWithText("Pin reply").performScrollTo()
            keepStill(pin)
            ui.onNodeWithText("Unpin reply").assertDoesNotExist()
            pin.performClick()
            ui.runOnIdle { assertEquals("Pin reply 20", chosen) }
        }
    }

    @Test fun directoryHoldKeepsArchiveWhileTheRowUpdates() {
        var selected = -1
        show({ tick ->
            val row = AgentListing("one", "Working $tick", "codex", "/tmp", "running")
            ChatListRow(row, busy = false, enabled = true, canArchive = true, select = {},
                openNew = {}, archive = { selected = tick })
        }) {
            ui.onNodeWithText("Working 0").performTouchInput { longClick() }
            val archive = ui.onNode(hasText("Archive") and hasClickAction())
            keepStill(archive)
            archive.performClick()
            ui.runOnIdle { assertEquals(20, selected) }
        }
    }

    @Test fun artifactHoldSurvivesMetadataUpdates() {
        show({ tick ->
            ArtifactCell(FeedArtifact("/docs/notes.txt", FeedArtifactKind.Text, detail = "Size $tick"), false) {}
        }) {
            ui.onNodeWithText("notes.txt").performTouchInput { longClick() }
            keepStill(ui.onNodeWithText("Copy Path"))
        }
    }

    @Test fun previewMoreKeepsTheOriginalOptionsWhileTextLoads() {
        show({ tick ->
            PreviewBar(FeedArtifact("/docs/notes.txt", FeedArtifactKind.Text), 0, 1, back = {},
                available = tick > 0, text = if (tick > 0) "Contents" else null)
        }) {
            ui.onNodeWithTag("artifact.more").performClick()
            keepStill(ui.onNodeWithText("Copy Path"))
            ui.onNodeWithText("Copy Contents").assertDoesNotExist()
            ui.onNodeWithText("Save to Files").assertDoesNotExist()
        }
    }

    @Test fun tabHistoryHoldsLabelsAndResolvesCurrentSelection() {
        var selected = ""
        show({ tick ->
            val tabs = listOf(WsTab("a", "A $tick", "agent"), WsTab("b", "B $tick", "browser"))
            WorkspaceTabHistory(tabs, listOf("a", "b"), select = { selected = it.title }, dismiss = {})
        }) {
            val entry = ui.onNodeWithText("A 0")
            keepStill(entry)
            entry.performClick()
            ui.runOnIdle { assertEquals("A 20", selected) }
        }
    }

    @Test fun pageBackTapsOnceAndHoldsOnlyEarlierPages() = checkHistory(BrowserDirection.Back)

    @Test fun pageForwardTapsOnceAndHoldsOnlyLaterPages() = checkHistory(BrowserDirection.Forward)

    private fun checkHistory(direction: BrowserDirection) {
        val browser = BrowserState("https://example.org").apply { canBack = true; canForward = true }
        val step = if (direction == BrowserDirection.Back) -1 else 1
        val steps = mutableListOf<Int>()
        var snapshots = 0
        var visit = ""
        show({ tick ->
            BrowserBar(
                browser, false, back = { steps += -1 }, forward = { steps += 1 }, reload = {},
                pages = { side ->
                    snapshots++
                    browserHistoryPages(side, size = 5, cursor = 2) { index ->
                        BrowserHistoryPage(index, "Page $index at $tick", "https://p$index.example.org")
                    }
                },
                visit = { visit = "${it.title} via $tick" }, choose = {},
            )
        }) {
            val button = ui.onNodeWithContentDescription("Page ${direction.name}").assertIsEnabled()
            button.performTouchInput { click() }
            ui.runOnIdle {
                assertEquals(listOf(step), steps)
                assertEquals(0, snapshots)
            }
            button.performTouchInput { longClick() }
            val nearest = ui.onNodeWithText("Page ${2 + step} at 0")
            val far = ui.onNodeWithText("Page ${2 + 2 * step} at 0")
            assertTrue(nearest.fetchSemanticsNode().boundsInWindow.top < far.fetchSemanticsNode().boundsInWindow.top)
            ui.onNodeWithText("Page 2 at 0").assertDoesNotExist()
            ui.onNodeWithText("Page ${2 - step} at 0").assertDoesNotExist()
            ui.onNodeWithText("p${2 + step}.example.org").assertIsDisplayed()
            keepStill(far)
            far.performClick()
            ui.runOnIdle {
                assertEquals(listOf(step), steps)
                assertEquals(1, snapshots)
                assertEquals("Page ${2 + 2 * step} at 0 via 20", visit)
                browser.canBack = false
                browser.canForward = false
            }
            button.assertIsNotEnabled()
        }
    }

    @Test fun inspectorMoreHoldsThroughArrivalsAndCopiesLatestMatchesInOrder() {
        val journal = AgentEventJournal("a")
        val copied = AtomicReference("")
        fun append(seq: Int, kind: String) = journal.record(JSONObject().put("sessionId", "a").put("seq", seq)
            .put("kind", kind).put("dir", "mux"))
        append(1, "match")
        append(2, "skip")
        show({ AgentEventInspector(journal, copyText = copied::set) {} }) {
            ui.onNodeWithTag("chat.inspector.filter").performTextInput("MATCH")
            ui.waitUntil(5_000) { ui.onAllNodesWithText("1 of 2 events").fetchSemanticsNodes().isNotEmpty() }
            ui.onNodeWithTag("chat.inspector.more").performClick()
            val copy = ui.onNodeWithText("Copy as JSON Lines").assertIsEnabled()
            keepStill(copy) { append(it + 2, if (it % 2 == 0) "match" else "skip") }
            copy.performClick()
            ui.waitUntil(5_000) { copied.get().isNotEmpty() }
            assertEquals(listOf(1) + (4..22 step 2).toList(), copied.get().lines().map { JSONObject(it).getInt("seq") })
            ui.onNodeWithTag("chat.inspector.more").performClick()
            ui.onNodeWithText("Clear").assertIsEnabled().performClick()
            ui.waitUntil(5_000) { ui.onAllNodesWithText("No events yet").fetchSemanticsNodes().isNotEmpty() }
            ui.onNodeWithTag("chat.inspector.more").performClick()
            ui.onNodeWithText("Copy as JSON Lines").assertIsNotEnabled()
            ui.onNodeWithText("Clear").assertIsNotEnabled()
        }
    }

    @Test fun inspectorOpensFromSessionInfoShowsDetailAndDisablesCopyForNoMatches() {
        val journal = demoAgentJournal()
        val copied = AtomicReference("")
        val open = mutableIntStateOf(0)
        show({
            if (open.intValue == 0) {
                AgentDetail("Session info", "Demo", inspect = { open.intValue++ }) {}
            } else {
                AgentEventInspector(journal, copyText = copied::set) { open.intValue = 0 }
            }
        }) {
            ui.onNodeWithTag("chat.info.inspector").performClick()
            ui.onAllNodesWithTag("chat.inspector.row")[0].assertTextContains("seq 5", substring = true).performClick()
            ui.waitUntil(5_000) { ui.onAllNodesWithText("transport refactor", substring = true).fetchSemanticsNodes().isNotEmpty() }
            ui.onNodeWithTag("chat.inspector.json").assertIsDisplayed()
            ui.onNodeWithTag("chat.inspector.copy").performClick()
            ui.runOnIdle { assertEquals(5, JSONObject(copied.get()).getInt("seq")) }
            ui.onNodeWithTag("chat.inspector.back").performClick()
            ui.onNodeWithTag("chat.inspector.filter").performTextInput("absent")
            ui.waitUntil(5_000) { ui.onAllNodesWithText("No matching events").fetchSemanticsNodes().isNotEmpty() }
            ui.onNodeWithTag("chat.inspector.more").performClick()
            ui.onNodeWithText("Copy as JSON Lines").assertIsNotEnabled()
            ui.onNodeWithText("Clear").assertIsEnabled()
        }
    }
}
