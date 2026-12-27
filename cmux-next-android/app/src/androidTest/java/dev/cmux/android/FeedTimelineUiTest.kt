package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.unit.dp
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Run only against the debug demo. Leaving a test restores the selected demo team and
 * removes its temporary read marks so later captures never inherit an archived row. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class FeedTimelineUiTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun launch(scene: String, verify: (MainActivity) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val team = "feed-test-${UUID.randomUUID()}"
        val before = prefs.getString("activeTeam", null)
        val beforeTab = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            prefs.edit().putString("activeTeam", team).apply()
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                lateinit var activity: MainActivity
                scenario.onActivity { activity = it }
                compose.waitForIdle()
                verify(activity)
            }
        } finally {
            val edit = prefs.edit().putString("activeTeam", before).putString("tab", beforeTab)
            prefs.all.keys.filter { it.startsWith("feed.$team.") }.forEach { edit.remove(it) }
            edit.apply()
        }
    }

    @Test fun feedEquationsReachASynchronizedWebViewPaint() = launch("feed-permission") {
        compose.waitUntil(30_000) {
            compose.onAllNodesWithTag("math.display", useUnmergedTree = true)
                .fetchSemanticsNodes().isNotEmpty()
        }
        compose.onAllNodesWithTag("math.display", useUnmergedTree = true)[0].assertIsDisplayed()
        compose.onNodeWithText("Allow once").assertIsDisplayed()
    }

    @Test fun failedRefreshKeepsPostsWhenRetrying() = launch("feed-error") {
        compose.onNodeWithText("Not connected to your Mac.").assertIsDisplayed()
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
        compose.onNodeWithText("No events").assertDoesNotExist()
        compose.onNodeWithTag("feed.retry").assertIsEnabled().performClick()
        compose.onNodeWithTag("feed.retry").assertDoesNotExist()
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
    }

    @Test fun dismissingRefreshErrorDoesNotDropOrReplacePosts() = launch("feed-error") {
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
        compose.onNodeWithContentDescription("Dismiss").performClick()
        compose.onNodeWithTag("feed.retry").assertDoesNotExist()
        compose.onNodeWithText("Not connected to your Mac.").assertDoesNotExist()
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
    }

    @Test fun filterMenuUsesTheWorkspaceListAndMarksEvenFilteredOutItems() = launch("feed") {
        fun filter() = compose.onNodeWithTag("feed.filter").performClick()
        filter()
        compose.onNodeWithTag("feed.clearAllNotifications").assertDoesNotExist()
        compose.onNodeWithText("Notifications").assertDoesNotExist()
        compose.onNodeWithText("Files").assertDoesNotExist()
        compose.onNodeWithText("Review changes").assertDoesNotExist()
        compose.onNodeWithTag("feed.workspace.fleet").assertIsOn()
        compose.onNodeWithTag("feed.workspace.cmux").assertIsOn().performClick()
        compose.onNodeWithTag("feed.row.f-question").assertDoesNotExist()
        filter()
        compose.onNodeWithTag("feed.workspace.cmux").assertIsOff()
        compose.onNodeWithTag("feed.markAllRead").assertIsEnabled().performClick()
        filter()
        compose.onNodeWithTag("feed.markAllRead").assertIsNotEnabled()
        compose.onNodeWithTag("feed.workspace.cmux").performClick()
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
        compose.onNodeWithText("Nightly", useUnmergedTree = true).assertExists()
    }

    @Test fun bulkReadsStayLocalWhenTheStoreIsReopened() = launch("feed") { activity ->
        val prefs = activity.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val root = feedScope(prefs)
        val sample = FeedSamples.posts(0L).first()
        val rows = (1..510).map { sample.copy(id = "row-$it") }
        val marks = FeedMarks(prefs, root)
        marks.markAll(rows)
        assertEquals(510, marks.read.size)
        assertTrue(marks.individualReads.isEmpty())
        val reopened = FeedMarks(prefs, root)
        assertEquals(500, reopened.read.size)
        assertTrue(reopened.individualReads.isEmpty())
        reopened.unread("row-1")
        reopened.mark(setOf("row-1"))
        assertEquals(setOf("row-1"), FeedMarks(prefs, root).individualReads)
    }

    @Test fun emptyFeedKeepsWorkspaceTogglesAndDisablesLocalMarkAll() = launch("feed-empty") {
        compose.onNodeWithTag("feed.filter").performClick()
        compose.onNodeWithTag("feed.markAllRead").assertIsNotEnabled()
        compose.onNodeWithTag("feed.workspace.cmux").assertIsOn()
        compose.onNodeWithTag("feed.clearAllNotifications").assertDoesNotExist()
    }

    @Test fun macRequestsHaveOneLinkAndNoAgentOrTerminalActions() = launch("feed") { activity ->
        val payload = """{"items":[
            {"id":"fi_review","title":"[pay](https://evil.example) **now**","body":"Review in GitHub",
             "source":"GitHub","url":"https://github.com/acme/app/pull/1"},
            {"id":"fi_auth","title":"Sign in to GitHub","kind":"signIn"}
        ]}"""
        val (review, signIn) = requireNotNull(MacFeedRequest.parse(payload.encodeToByteArray()))
            .map { it.post("mac", "Studio") }
        val row = mutableStateOf(review)
        val events = mutableListOf<FeedAction>()
        compose.runOnUiThread {
            activity.setContent {
                MaterialTheme {
                    FeedCard(row.value, read = false, pending = false, replying = false, revealed = false,
                        replies = emptyList(), failure = null, reveal = {}, action = { events += it },
                        answer = { error("No agent") }, reply = { error("No chat") })
                }
            }
        }
        compose.onNodeWithText("[pay](https://evil.example) **now**\n\nReview in GitHub", useUnmergedTree = true)
            .assertIsDisplayed()
        compose.onNodeWithText("Open in Terminal").assertDoesNotExist()
        compose.onNodeWithTag("feed.action.${review.id}.REPLY").assertDoesNotExist()
        compose.onNodeWithTag("feed.row.${review.id}").performClick()
        compose.onNodeWithTag("feed.action.${review.id}.OPEN").assertIsDisplayed().performClick()
        compose.runOnIdle {
            assertEquals(listOf(FeedAction.OPEN, FeedAction.OPEN), events)
            row.value = signIn
        }
        compose.onNodeWithText("Continue on Studio.", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("feed.action.${signIn.id}.OPEN").assertDoesNotExist()
        compose.onNodeWithTag("feed.action.${signIn.id}.REPLY").assertDoesNotExist()
        compose.onNodeWithTag("feed.row.${signIn.id}").performClick()
        compose.runOnIdle { assertEquals(FeedAction.READ, events.last()) }
        compose.onNodeWithContentDescription("Event actions").performClick()
        compose.onNodeWithText("Open link").assertDoesNotExist()
        compose.onNodeWithText("Mute this workspace").assertDoesNotExist()
        compose.onNodeWithText("Done").performClick()
        compose.runOnIdle { assertEquals(FeedAction.DONE, events.last()) }
    }

    @Test fun arrivalsPreserveVisibleReader() = launch("feed") { activity ->
        // Drive an actual arrival while the list is scrolled, between the two measurements.
        lateinit var model: FeedModel
        compose.runOnUiThread {
            val prefs = activity.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
            val identity = IdentityService(activity)
            val live = LiveSession(identity, prefs, true)
            activity.setContent {
                CompositionLocalProvider(LocalDemo provides true, LocalPrefs provides prefs,
                    LocalLive provides live, LocalIdentity provides identity) {
                    MaterialTheme {
                        FeedProvider(true, prefs.getString("activeTeam", null)) {
                            val feed = requireNotNull(LocalFeed.current)
                            SideEffect { model = feed.model }
                            FeedRoute("feed", menu = {}, open = {})
                        }
                    }
                }
            }
        }
        compose.onNodeWithTag("feed.list").performScrollToIndex(3)
        fun y() = compose.onNodeWithTag("feed.row.f-permission").assertIsDisplayed().getUnclippedBoundsInRoot().top
        val before = y()
        compose.runOnIdle { model.demoArrivals() }
        compose.onNodeWithTag("feed.newPill").assertIsDisplayed()
        assertTrue((y() - before) in (-1).dp..1.dp)
    }

    @Test fun longMarkdownHasBoundedCollapsedHeight() {
        // Rich Markdown stays native. Only the two Temml displays in the math
        // card can own web engines and scrolling away must release them.
        fun countWebViews(view: View): Int = when (view) {
            is WebView -> 1
            is ViewGroup -> (0 until view.childCount).sumOf { countWebViews(view.getChildAt(it)) }
            else -> 0
        }
        launch("feed-long") { activity ->
            val list = compose.onNodeWithTag("feed.list")
            repeat(12) { index ->
                list.performScrollToIndex(index * 2)
                val equation = hasTestTag("math.display") or hasTestTag("math.loading")
                val math = hasAnyAncestor(hasTestTag("feed.body.f-math"))
                compose.onAllNodes(equation and !math, useUnmergedTree = true).assertCountEquals(0)
                val cards = compose.onAllNodesWithTag("feed.body.f-math", useUnmergedTree = true)
                    .fetchSemanticsNodes().size
                compose.runOnIdle {
                    val engines = countWebViews(activity.window.decorView)
                    assertTrue("Unexpected WebViews at item ${index * 2}: $engines for $cards math cards",
                        engines <= 2 * cards)
                }
            }
        }
        launch("feed-show-more") {
            val body = compose.onNodeWithTag("feed.body.f-long", useUnmergedTree = true)
            fun height() = body.getUnclippedBoundsInRoot().let { it.bottom - it.top }
            val expanded = height()
            compose.onNodeWithText("Show less", useUnmergedTree = true).performScrollTo().performClick()
            compose.onNodeWithText("Show more", useUnmergedTree = true).assertExists()
            assertTrue(height() < expanded)
        }
    }

    @Test fun newPillKeepsReaderInPlaceAndJumpsToLatest() = launch("feed-new") {
        compose.onNodeWithTag("feed.newPill").assertIsDisplayed().performClick()
        compose.onNodeWithTag("feed.row.live-review").assertIsDisplayed()
        compose.onNodeWithTag("feed.newPill").assertDoesNotExist()
    }

    @Test fun replyRevealsAboveKeyboardAndSendsThroughRustAction() = launch("feed-reply") {
        compose.onNodeWithTag("feed.reply.field.f-pricing", useUnmergedTree = true)
            .assertIsDisplayed().assertIsFocused().performTextInput("Check the staging build")
        compose.onNodeWithTag("feed.reply.send.f-pricing", useUnmergedTree = true)
            .assertIsDisplayed().performClick()
        compose.waitUntil(10_000) {
            compose.onAllNodesWithText("You replied", useUnmergedTree = true)
                .fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText("Check the staging build", useUnmergedTree = true).performScrollTo().assertIsDisplayed()
    }

    @Test fun groupedHistoryExpandsAndCloses() = launch("feed-finished") {
        val list = compose.onNodeWithTag("feed.list")
        list.performScrollToNode(hasTestTag("feed.fold.f-run-4"))
        compose.onNodeWithTag("feed.fold.f-run-4").performClick()
        list.performScrollToNode(hasTestTag("feed.row.f-run-3"))
        compose.onNodeWithTag("feed.row.f-run-3").assertIsDisplayed()
        list.performScrollToNode(hasTestTag("feed.fold.f-run-4"))
        compose.onNodeWithTag("feed.fold.f-run-4").performClick()
        compose.onNodeWithTag("feed.row.f-run-3").assertDoesNotExist()
    }

    @Test fun freshNeedsYouFilterShowsTheFirstQuestionAndNoPricingRow() = launch("feed-ask") {
        compose.onNodeWithTag("feed.chip.NEEDS_YOU").assertIsSelected()
        compose.onNodeWithTag("feed.chip.ALL").assertIsNotSelected()
        compose.onNodeWithText("RELEASE", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("1 of 3", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("feed.row.f-pricing").assertDoesNotExist()
        compose.onNodeWithTag("feed.chip.ALL").performClick().assertIsSelected()
        compose.onNodeWithTag("feed.list").performScrollToNode(hasTestTag("feed.row.f-pricing"))
        compose.onNodeWithTag("feed.row.f-pricing").assertIsDisplayed()
    }

    @Test fun permissionSceneKeepsEarlierRowsAndAllOfferedActions() = launch("feed-permission") {
        compose.onNodeWithContentDescription("Copy command").assertIsDisplayed()
        for (key in listOf("ALLOW", "ALWAYS_ALLOW", "DENY")) {
            compose.onNodeWithTag("feed.permission.f-permission.$key").assertIsDisplayed()
        }
        compose.onNodeWithTag("feed.permission.f-permission.ALWAYS_DENY").assertDoesNotExist()
        compose.onNodeWithTag("feed.list").performScrollToIndex(0)
        compose.onNodeWithTag("feed.chip.ALL").assertIsSelected()
        compose.onNodeWithTag("feed.row.f-question").assertIsDisplayed()
    }

    @Test fun anExplicitLastingChoiceDisplaysItsOwnResult() = launch("feed-permission") {
        compose.onNodeWithTag("feed.permission.f-permission.ALWAYS_ALLOW").performClick()
        compose.waitUntilAtLeastOneExists(hasText("Allowed: Always allow"), 10_000)
        compose.onNodeWithText("Allowed: Always allow").assertIsDisplayed()
        compose.onNodeWithText("Allowed once", useUnmergedTree = true).assertDoesNotExist()
    }

    @Test fun clearingAnEmptyFilterLeavesWorkspaceMutesIntact() = launch("feed-empty") {
        compose.onNodeWithTag("feed.filter").performClick()
        compose.onNodeWithTag("feed.workspace.cmux").performClick()
        compose.onNodeWithText("No events").assertIsDisplayed()
        compose.onNodeWithTag("feed.chip.NEEDS_YOU").performClick()
        compose.onNodeWithText("No matching events").assertIsDisplayed()
        compose.onNodeWithText("Show all").performScrollTo().performClick()
        compose.onNodeWithTag("feed.chip.ALL").assertIsSelected()
        compose.onNodeWithTag("feed.filter").performClick()
        compose.onNodeWithTag("feed.workspace.cmux").assertIsOff()
    }

    @Test fun fullSwipeOfPermissionDeniesAndNeverApproves() = launch("feed-permission") {
        compose.onNodeWithTag("feed.row.f-permission").performTouchInput { swipeLeft() }
        compose.waitUntil(10_000) {
            compose.onAllNodesWithText("Denied", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText("Denied", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Allowed once", useUnmergedTree = true).assertDoesNotExist()
    }

    @Test fun fullSwipeOfFinishedItemOffersUndo() = launch("feed-finished") {
        compose.onNodeWithTag("feed.row.f-pricing").performTouchInput { swipeLeft() }
        compose.onNodeWithTag("feed.row.f-pricing").assertDoesNotExist()
        compose.onNodeWithText("Undo").performClick()
        compose.onNodeWithTag("feed.row.f-pricing").assertIsDisplayed()
    }
}
