package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.view.inputmethod.EditorInfo
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ChiefRecipientPickerDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun launch(scene: String = "chief-compose-many", look: String = "light",
                       block: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", look)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitForIdle()
                block(it)
            }
        } finally {
            prefs.edit().putString("tab", previousTab).apply()
        }
    }

    private fun checkKeyboard(scenario: ActivityScenario<MainActivity>, visible: Boolean) {
        ui.waitUntil(10_000) {
            var ready = false
            scenario.onActivity {
                val insets = ViewCompat.getRootWindowInsets(it.window.decorView)
                val ime = WindowInsetsCompat.Type.ime()
                ready = insets != null && insets.isVisible(ime) == visible && (insets.getInsets(ime).bottom > 0) == visible
            }
            ready
        }
    }

    @Test fun contactsSheetIsAlphabeticalAndReturnsToFocusedToField() = launch { scenario ->
        checkKeyboard(scenario, true)
        ui.onNodeWithTag("compose.to").assertIsFocused().performTextInput("Build")
        ui.onNodeWithContentDescription("All recipients").performClick()
        ui.onNodeWithTag("recipient.contacts.sheet").assertIsDisplayed()
        checkKeyboard(scenario, false)
        ui.onNodeWithTag("recipient.contacts.index.C").assertIsDisplayed().performClick()
        ui.onNodeWithTag("recipient.contacts.index.#").assertIsDisplayed().performClick()
        ui.onNodeWithTag("recipient.contacts.list").assertIsDisplayed()
        ui.onNode(hasSetTextAction() and hasAnyAncestor(hasTestTag("recipient.contacts.sheet"))).assertDoesNotExist()
        ui.onNodeWithTag("recipient.contacts.back").performClick()
        checkKeyboard(scenario, true)
        ui.onNodeWithTag("compose.to").assertIsFocused().assertTextContains("Build")
    }

    @Test fun contactsPickerKeepsDraftWhenClosed() = launch { scenario ->
        ui.onNodeWithTag("compose.message").performClick().performTextInput("draft")
        ui.onNodeWithContentDescription("All recipients").performClick()
        ui.onNodeWithTag("recipient.contacts.close").performClick()
        checkKeyboard(scenario, true)
        ui.onNodeWithTag("compose.message").assertIsFocused().assertIsDisplayed().assertTextContains("draft")
    }

    @Test fun directPickerHasTwoDistinctBuildersAndSelectingOneExcludesIt() {
        for (look in listOf("light", "dark")) launch("chief-compose-picker", look) { scenario ->
            ui.onNodeWithTag("recipient.contacts.sheet").assertIsDisplayed()
            ui.onNodeWithTag("recipient.contacts.conv-builder").assertIsDisplayed().assertTextEquals("Builder")
            ui.onNodeWithTag("recipient.contacts.conv-builder-2").assertIsDisplayed().assertTextEquals("Builder").performClick()
            checkKeyboard(scenario, true)
            ui.onNodeWithTag("compose.to").assertIsFocused()
            ui.onNodeWithTag("compose.existing").assertIsDisplayed()
            ui.onNodeWithContentDescription("All recipients").performClick()
            ui.onNodeWithTag("recipient.contacts.conv-builder").assertIsDisplayed()
            ui.onNodeWithTag("recipient.contacts.conv-builder-2").assertDoesNotExist()
        }
    }

    @Test fun typedAgentFiltersInToFieldAndUsesWorkspaceNames() = launch("chief-compose-agent") { scenario ->
        checkKeyboard(scenario, true)
        ui.onNodeWithTag("compose.to").assertIsFocused().assertTextContains("Claude")
        for (workspace in listOf("cmux", "cmux-next-ios", "fleet", "zed")) {
            ui.onNodeWithTag("compose.suggestions").performScrollToNode(hasText("Claude · $workspace"))
            ui.onNodeWithText("Claude · $workspace").assertIsDisplayed()
        }
    }

    @Test fun unresolvedRecipientsShowRefusalOnlyOnSendAndKeepDraft() {
        for (scene in listOf("chief-compose-invalid", "chief-compose-multiple")) launch(scene) { scenario ->
            checkKeyboard(scenario, true)
            ui.onNodeWithTag("compose.notice").assertDoesNotExist()
            ui.onNodeWithTag("compose.message").performClick().performTextInput("draft")
            ui.onNodeWithContentDescription("Send").performClick()
            ui.onNodeWithTag("compose.notice").assertIsDisplayed()
            ui.onNodeWithTag("compose.message").assertTextContains("draft")
            ui.onNodeWithTag("compose.to").assertIsFocused()
        }
    }

    @Test fun firstBackspaceHighlightsAndSecondRemovesWithoutLosingTheMessage() {
        for (look in listOf("light", "dark")) launch("chief-compose-invalid", look) { scenario ->
            checkKeyboard(scenario, true)
            val token = ui.onNodeWithTag("compose.token.h:unknown")
            val to = ui.onNodeWithTag("compose.to")
            ui.onNodeWithTag("compose.message").performClick().performTextInput("draft")
            to.performClick().assertIsFocused()
            token.assertIsNotSelected()
            to.performKeyInput { pressKey(Key.Backspace) }
            token.assertIsSelected().assertTextContains("Unknown")
            to.performKeyInput { pressKey(Key.Backspace) }
            token.assertDoesNotExist()
            to.assertIsFocused().assertTextEquals("")
            ui.onNodeWithTag("compose.message").assertTextContains("draft")
            ui.onNodeWithTag("compose.suggestions").assertIsDisplayed()
        }
    }

    @Test fun tapSelectsAnyRecipientAndBackspaceLeavesTypedQueryIntact() = launch("chief-compose-multiple") { scenario ->
        checkKeyboard(scenario, true)
        val first = ui.onNodeWithTag("compose.token.c:main")
        val second = ui.onNodeWithTag("compose.token.c:conv-builder")
        val to = ui.onNodeWithTag("compose.to")
        first.performTouchInput { click() }
        first.assertIsSelected()
        second.assertIsNotSelected()
        to.performTouchInput { click() }
        first.assertIsNotSelected().performClick()
        to.performTextInput("Re")
        first.assertIsNotSelected().performClick()
        first.assertIsSelected()
        to.performKeyInput { pressKey(Key.Backspace) }
        first.assertDoesNotExist()
        second.assertIsNotSelected()
        to.assertTextEquals("Re").performKeyInput { pressKey(Key.Backspace) }
        to.assertTextEquals("R")
        second.performClick().assertIsSelected()
        ui.onNodeWithTag("compose.message").performClick()
        second.assertIsNotSelected()
    }

    @Test fun imeCanDeleteWithoutKeyEventsAndKeepsTheRemainingChief() = launch("chief-compose-multiple") { scenario ->
        checkKeyboard(scenario, true)
        val second = ui.onNodeWithTag("compose.token.c:conv-builder")
        ui.onNodeWithTag("compose.to").assertIsFocused()
        scenario.onActivity {
            val connection = requireNotNull(it.currentFocus?.onCreateInputConnection(EditorInfo()))
            check(connection.deleteSurroundingText(1, 0))
        }
        second.assertIsSelected()
        scenario.onActivity {
            val connection = requireNotNull(it.currentFocus?.onCreateInputConnection(EditorInfo()))
            check(connection.deleteSurroundingTextInCodePoints(1, 0))
        }
        second.assertDoesNotExist()
        ui.onNodeWithTag("compose.token.c:main").assertIsNotSelected()
        ui.onNodeWithTag("compose.existing").assertIsDisplayed()
    }
}
