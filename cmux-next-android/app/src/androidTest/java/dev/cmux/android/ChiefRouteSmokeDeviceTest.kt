package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** ART on API 35 rejected ChiefThread's original DEX method during class
 * verification. Exercise actual activity routes so JVM tests cannot mask it. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ChiefRouteSmokeDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", "light")
        }
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val existingZoom = prefs.contains("chief.zoom")
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                verify()
            }
        } finally {
            val edit = prefs.edit().putString("tab", previousTab)
            if (!existingZoom) edit.remove("chief.zoom")
            edit.apply()
        }
    }

    private fun awaitTag(tag: String) {
        compose.waitUntil(10_000) {
            compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun assertCoreChrome() {
        awaitTag("chief.header")
        compose.onNodeWithTag("chief.header").assertIsDisplayed()
        compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
        compose.onNodeWithTag("chief.field").assertIsDisplayed()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("chief.controls").assertIsDisplayed()
    }

    @Test fun chiefInfoIsAFullPageAndMessageReturnsToTheSameComposer() = launch("chief-info") {
        compose.onNodeWithTag("chief.info.page").assertIsDisplayed()
        compose.onNodeWithTag("chief.info.back").assertIsDisplayed()
        compose.onNodeWithTag("chief.info.message").assertIsDisplayed()
        compose.onNodeWithText("Hide Alerts").assertIsDisplayed()
        compose.onNodeWithText("Send Read Receipts").assertIsDisplayed()
        compose.onNodeWithTag("chief.info.message").performClick()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("shell.tab.chief").assertIsDisplayed()
    }

    @Test fun chiefInfoBackReturnsToTheSameComposer() = launch("chief-info") {
        compose.onNodeWithTag("chief.info.back").performClick()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("chief.info.page").assertDoesNotExist()
    }

    @Test fun chiefRootOpensHistoryAndComposer() = launch("chief") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.message.approval", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Message Chief").assertIsDisplayed()
    }

    @Test fun chiefInfoTakesTheThreadAreaAndKeepsRootTabs() = launch("chief-info") {
        awaitTag("chief.info.page")
        val page = compose.onNodeWithTag("chief.info.page").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val shell = compose.onNodeWithTag("shell.drawer").fetchSemanticsNode().boundsInRoot
        val tab = compose.onNodeWithTag("shell.tab.chief").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        check(page.top == shell.top && page.width == shell.width && page.height > shell.height * .60f)
        check(page.bottom <= tab.top)
        compose.onNodeWithTag("chief.transcript").assertDoesNotExist()
        compose.onNodeWithTag("chief.settings.status").assertTextEquals("Not connected to your Mac")
        compose.onNodeWithTag("chief.settings.stop").assertIsNotEnabled()
        compose.onNodeWithTag("chief.settings.hideAlerts").performScrollTo().assertIsDisplayed()
        compose.onNodeWithTag("chief.settings.readReceipts").performScrollTo().assertIsDisplayed()
        compose.onNodeWithTag("chief.settings.aiConsent").performScrollTo().assertIsDisplayed()
        compose.onNodeWithTag("chief.info.back").performClick()
        assertCoreChrome()
        compose.onNodeWithTag("chief.info.page").assertDoesNotExist()
    }

    @Test fun chiefInfoMessageReturnsToTheFocusedDraft() = launch("chief") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).performTextInput("Keep my draft")
        compose.onNode(hasText("Chief") and hasClickAction() and !hasTestTag("shell.tab.chief")).performClick()
        awaitTag("chief.info.page")
        compose.onNodeWithTag("chief.settings.status").assertTextEquals("Runs in the review demo")
        compose.onNodeWithTag("chief.info.message").performClick()
        awaitTag("chief.header")
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true)
            .assertIsFocused().assertTextContains("Keep my draft")
        compose.onNodeWithTag("chief.info.page").assertDoesNotExist()
    }

    @Test fun chiefInfoLeadingEdgeReturnsWithoutOpeningTeams() = launch("chief-info") {
        awaitTag("chief.info.page")
        compose.onNodeWithTag("chief.info.page").performTouchInput {
            swipe(Offset(2f, center.y), Offset(width * .8f, center.y), 300)
        }
        assertCoreChrome()
        compose.onNodeWithText("Teams").assertDoesNotExist()
        compose.onNodeWithTag("chief.info.page").assertDoesNotExist()
    }

    @Test fun chiefQuestionIsOneBubbleWithTheUsualComposer() = launch("chief-question") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.message.ask", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Allow Claude in cmux to run cargo test -p cmux-mobile-link?").assertIsDisplayed()
        compose.onNodeWithText("Allow").assertDoesNotExist()
        compose.onNodeWithText("Don't Allow").assertDoesNotExist()
        compose.onNodeWithText("Submit").assertDoesNotExist()
    }

    @Test fun moreMenuRoutesOtherChiefAndConversationBackToRoot() = launch("chief") {
        assertCoreChrome()
        compose.onNodeWithContentDescription("More").performClick()
        awaitTag("chief.menu.row.conv-builder")
        compose.onNodeWithTag("chief.menu.row.main").assertDoesNotExist()
        compose.onNodeWithTag("chief.menu.row.conv-builder-2").assertTextContains("Nightly packaging is done.")
        compose.onNodeWithTag("chief.menu.row.conv-builder")
            .assertTextContains("I opened the release branch and bumped the version.").performClick()
        compose.onNodeWithContentDescription("Back to Chief").assertIsDisplayed()
        compose.onNodeWithText("Message Builder").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back to Chief").performClick()
        compose.onNodeWithContentDescription("Open teams").assertIsDisplayed()
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Conversations").performScrollTo().performClick()
        compose.onNodeWithTag("chief.menu.row.conv-builder").assertDoesNotExist()
        compose.onNodeWithTag("chief.menu.row.conv-design").performScrollTo().performClick()
        compose.onNodeWithText("Message Design").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back to Chief").performClick()
        compose.onNodeWithText("Message Chief").assertIsDisplayed()
    }

    @Test fun mainRecipientSendsOnRootWithoutMirroringItsHistory() = launch("chief-compose-picked") {
        awaitTag("compose.existing")
        compose.onNodeWithTag("chief.transcript").assertDoesNotExist()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).performTextInput("Check the build")
        compose.onNodeWithContentDescription("Send").performClick()
        awaitTag("chief.header")
        compose.onNodeWithTag("compose.existing").assertDoesNotExist()
        compose.onNodeWithContentDescription("Open teams").assertIsDisplayed()
        compose.onNodeWithText("Check the build").assertIsDisplayed()
    }

    @Test fun chiefFailureRouteKeepsRetryableChrome() = launch("chief-error") {
        assertCoreChrome()
        compose.onNodeWithText("Open Chief on your Mac, then try again.").assertIsDisplayed()
        compose.onNodeWithText("Try Again").assertIsDisplayed()
    }

    @Test fun chiefEmptyRouteKeepsStartPromptAndComposer() = launch("chief-empty") {
        assertCoreChrome()
        compose.onNodeWithText("Start a conversation").assertIsDisplayed()
        compose.onNodeWithContentDescription("Add").assertIsDisplayed()
    }

    @Test fun chiefLoadingRouteKeepsHeaderAndComposerWhileWaiting() = launch("chief-loading") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
        compose.onNodeWithText("Message Chief").assertIsDisplayed()
    }

    @Test fun chiefHistoryRouteStartsAtTheBottom() = launch("chief-history") {
        assertCoreChrome()
        compose.onNodeWithText("Message 120").assertIsDisplayed()
    }

    @Test fun chiefHistoryMarkdownRouteShowsTranscriptAndMenu() = launch("chief-markdown") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.message.markdown", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("More").assertIsDisplayed()
    }
}
