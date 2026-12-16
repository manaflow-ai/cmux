package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.widget.EditText
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.espresso.Espresso.onView
import androidx.test.espresso.action.ViewActions.replaceText
import androidx.test.espresso.matcher.ViewMatchers.withContentDescription
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Test explicit debug routes only. No live account or provider is used. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class OnboardingDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun launch(scene: String, checkScreen: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val team = prefs.getString("activeTeam", null)
        val tab = prefs.getString("tab", null)
        val finished = prefs.takeIf { it.contains("setupFinished") }?.getBoolean("setupFinished", false)
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                checkScreen()
            }
        } finally {
            // Choosing Personal must not change the team used by later fixtures.
            val edit = prefs.edit().putString("activeTeam", team).putString("tab", tab)
            if (finished == null) edit.remove("setupFinished") else edit.putBoolean("setupFinished", finished)
            edit.apply()
        }
    }

    private fun nativeCode() = onView(withContentDescription(R.string.ios_design_codeboxes_label))

    private fun expectText(value: String) {
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(value).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText(value).assertIsDisplayed()
    }

    private fun checkCodeKeyboard() {
        compose.onNodeWithTag("onboarding.email.code").assertIsDisplayed()
        // The activity's insets describe the window *under* ModalBottomSheet.
        compose.waitUntil(12_000) {
            var ready = false
            nativeCode().check { view, failure ->
                if (failure != null) throw failure
                val input = view as EditText
                ready = input.isFocused && input.hasWindowFocus() &&
                    ViewCompat.getRootWindowInsets(input)?.isVisible(WindowInsetsCompat.Type.ime()) == true
            }
            ready
        }
    }

    @Test fun codeOpensWithTheKeyboardAndKeepsItAfterRejection() = launch("email-code") {
        compose.onNodeWithText("Enter the code we sent to someone@example.com.").assertIsDisplayed()
        checkCodeKeyboard()
        compose.onNodeWithText("Resend in 0:", substring = true).assertIsNotEnabled()
        nativeCode().perform(replaceText("FWT88N"))
        expectText("Invalid code. Please try again.")
        checkCodeKeyboard()
        nativeCode().check { view, failure ->
            if (failure != null) throw failure
            assertTrue((view as EditText).text.isEmpty())
        }
        nativeCode().perform(replaceText("Your code is 424 242"))
        expectText("Type, scroll back, stop a process.")
    }

    @Test fun codeErrorGoesBackWithoutReopeningTheErrorOrCallingTheService() = launch("email-error") {
        checkCodeKeyboard()
        compose.onNodeWithText("Use a different email").performClick()
        val address = compose.onNodeWithContentDescription("Email")
        address.assertTextContains("someone@example.com")
        address.performTextReplacement("someone-else@example.com")
        compose.onNodeWithText("Continue").performClick()
        compose.onNodeWithText("Enter the code we sent to someone-else@example.com.").assertIsDisplayed()
        compose.onNodeWithText("Invalid code. Please try again.").assertDoesNotExist()
        checkCodeKeyboard()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithContentDescription("Close").performClick()
        compose.onNodeWithText("Continue with email").performClick()
        compose.onNodeWithText("What's your email?").assertIsDisplayed()
        compose.onNodeWithText("Continue").assertIsNotEnabled()
    }

    @Test fun personalStaysSelectableWhileTheTeamsLoad() = launch("teams-loading") {
        compose.onNodeWithTag("setup.teams.personal").assertIsEnabled()
        compose.onNodeWithTag("setup.teams.loading").assertIsDisplayed()
        compose.onNodeWithTag("setup.teams.create").assertDoesNotExist()
        compose.onNodeWithTag("setup.teams.personal").performClick()
        compose.onNodeWithText("Connect your Mac").assertIsDisplayed()
    }

    @Test fun createTeamOnlyEnablesAfterTypingAName() = launch("create-team") {
        val name = compose.onNodeWithContentDescription("Team name")
        val create = compose.onNodeWithText("Create team")
        create.assertIsNotEnabled()
        name.performTextReplacement("   ")
        create.assertIsNotEnabled()
        name.performTextReplacement("A team")
        create.assertIsEnabled()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithTag("setup.teams.choose").assertIsDisplayed()
    }

    @Test fun introPaginatesAndSkipStaysHiddenOnTheLastPage() = launch("setup") {
        compose.onNodeWithText("Type, scroll back, stop a process.").assertIsDisplayed()
        compose.onNodeWithText("Continue").performClick()
        compose.onNodeWithContentDescription("Your agent sessions, 2 of 4").assertIsSelected()
        compose.onNodeWithContentDescription("Your browser, 4 of 4").performClick()
        compose.onNodeWithText("Skip").assertDoesNotExist()
        compose.onNodeWithText("Continue").performClick()
        compose.onNodeWithText("Choose a space").assertIsDisplayed()
        compose.onNodeWithText("Create a team").performClick()
        compose.onNodeWithText("Create your team").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithText("Choose a space").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithContentDescription("Your browser, 4 of 4").assertIsSelected()
    }

    @Test fun aTeamLoadFailureKeepsPersonalAndRetry() = launch("teams-error") {
        compose.onNodeWithText("Personal").assertIsDisplayed()
        compose.onNodeWithText("Create a team").assertDoesNotExist()
        compose.onNodeWithText("Retry").performClick()
        compose.onNodeWithText("Create a team").assertIsDisplayed()
    }

    @Test fun firstSpaceCanBePersonalOrCreatedAndSignOutCancelsInPlace() = launch("teams-empty") {
        compose.onNodeWithText("Personal").assertIsDisplayed()
        compose.onNodeWithText("Create a team").assertIsDisplayed()
        compose.onNodeWithText("Manaflow").assertDoesNotExist()
        compose.onNodeWithText("Sign out").performClick()
        compose.onNodeWithText("Sign out and start over?").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Personal").performClick()
        compose.onNodeWithText("Connect your Mac").assertIsDisplayed()
    }

    @Test fun waitingForMacAdvancesToNotificationPrimer() = launch("pair") {
        compose.onNodeWithText("Connect your Mac").assertIsDisplayed()
        compose.onNodeWithText("Not now").performClick()
        compose.onNodeWithText("Turn on notifications").assertIsDisplayed()
        compose.onNodeWithText("Turn on notifications").performClick()
        compose.onNodeWithText("Preview notifications").assertIsDisplayed()
    }

    @Test fun reviewAccountShowsItsReadyMacWithoutSetupInstructions() = launch("setup-review") {
        compose.onNodeWithText("Skip").performClick()
        compose.onNodeWithText("MacBook Pro is ready").assertIsDisplayed()
        compose.onNodeWithText("Sign in to cmux on your Mac", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Continue").performClick()
        compose.onNodeWithText("Turn on notifications").assertIsDisplayed()
    }

    @Test fun demoWelcomeDoesNotStartOAuth() = launch("welcome") {
        for (provider in listOf("Apple", "Google", "GitHub")) {
            compose.onNodeWithText("Continue with $provider").performClick()
            compose.onNodeWithText("Sign-in is unavailable in the demo.", substring = true).assertIsDisplayed()
        }
        compose.onNodeWithText("Continue with email").performClick()
        compose.onNodeWithText("What's your email?").assertIsDisplayed()
    }
}
