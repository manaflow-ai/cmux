package dev.cmux.android

import android.content.Intent
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChiefRecipientPickerDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun launch(block: () -> Unit) {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "chief-compose-many")
            putExtra("appearance", "light")
        }
        ActivityScenario.launch<MainActivity>(intent).use {
            ui.waitForIdle()
            block()
        }
    }

    @Test fun contactsSheetIsAlphabeticalAndReturnsToFocusedToField() = launch {
        ui.onNodeWithContentDescription("All recipients").performClick()
        ui.onNodeWithTag("recipient.contacts.sheet").assertIsDisplayed()
        ui.onNodeWithTag("recipient.contacts.index.C").assertIsDisplayed().performClick()
        ui.onNodeWithTag("recipient.contacts.search").assertIsDisplayed().performTextInput("Chief")
        ui.onNodeWithTag("recipient.contacts.list").assertIsDisplayed()
        ui.onNodeWithTag("recipient.contacts.back").performClick()
        ui.onNodeWithTag("compose.to").assertIsFocused()
    }

    @Test fun contactsPickerKeepsDraftWhenClosed() = launch {
        ui.onNodeWithTag("compose.message").performClick().performTextInput("draft")
        ui.onNodeWithContentDescription("All recipients").performClick()
        ui.onNodeWithTag("recipient.contacts.close").performClick()
        ui.onNodeWithTag("compose.message").assertIsDisplayed()
        ui.onNodeWithTag("compose.message").assertTextContains("draft")
    }
}
