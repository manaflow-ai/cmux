package dev.cmux.android

import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** API 35 demo smoke for the More… selection path. It never contacts a Mac. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ChiefSelectionDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun launch(verify: () -> Unit) {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "chief")
            putExtra("appearance", "dark")
        }
        ActivityScenario.launch<MainActivity>(intent).use {
            ui.waitForIdle()
            verify()
        }
    }

    @Test fun moreStartsSelectionAndCancelRestoresComposer() = launch {
        val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
        bubble.performTouchInput { longClick() }
        ui.onNodeWithText("More…").performScrollTo().performClick()
        ui.onNodeWithContentDescription("Selected message").assertIsDisplayed()
        ui.onNodeWithContentDescription("Cancel selection").performClick()
        ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
    }

    @Test fun selectionTogglesRowsAndDeleteConfirmsLocally() = launch {
        val bubble = ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true)
        bubble.performTouchInput { longClick() }
        ui.onNodeWithText("More…").performScrollTo().performClick()
        ui.onNodeWithTag("chief.message.thanks", useUnmergedTree = true).performClick()
        ui.onNodeWithText("2 selected").assertIsDisplayed()
        ui.onNodeWithContentDescription("Delete selected messages").performClick()
        ui.onNodeWithText("Delete 2 Messages").assertIsDisplayed()
        ui.onNodeWithText("Delete").performClick()
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).assertDoesNotExist()
        ui.onNodeWithTag("chief.message.thanks", useUnmergedTree = true).assertDoesNotExist()
    }

    @Test fun selectedMessagesBecomeAnUnsentNewMessageInTranscriptOrder() = launch {
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).performTouchInput { longClick() }
        ui.onNodeWithText("More…").performScrollTo().performClick()
        ui.onNodeWithTag("chief.message.thanks", useUnmergedTree = true).performClick()
        ui.onNodeWithContentDescription("Forward selected messages").performClick()
        val text = ChiefSamples.thread("chief").takeLast(2).joinToString("\n") { it.body }
        ui.onNodeWithTag("compose.message", useUnmergedTree = true).assertTextEquals(text)
        ui.onNodeWithTag("compose.to", useUnmergedTree = true).assertIsFocused()
    }

    @Test fun cancellingDeleteKeepsSelectionAndBackReturnsToEditor() = launch {
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).performTouchInput { longClick() }
        ui.onNodeWithText("More…").performScrollTo().performClick()
        ui.onNodeWithContentDescription("Delete selected messages").performClick()
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithText("1 selected").assertIsDisplayed()
        androidx.test.espresso.Espresso.pressBack()
        ui.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
        ui.onNodeWithTag("chief.message.approval", useUnmergedTree = true).assertIsDisplayed()
    }
}
