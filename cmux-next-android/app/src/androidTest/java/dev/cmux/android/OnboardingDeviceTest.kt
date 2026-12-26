package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.widget.EditText
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.isDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createEmptyComposeRule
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
import androidx.test.espresso.matcher.RootMatchers.isDialog
import androidx.test.espresso.matcher.ViewMatchers.isRoot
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
            compose.onNodeWithText(value).isDisplayed()
        }
        compose.onNodeWithText(value).assertIsDisplayed()
    }

    // The activity sits under the sheet. Get the keyboard edge from the dialog's
    // window and compare the whole control, including any part clipped by scrolling.
    private fun aboveKeyboard(vararg controls: SemanticsNodeInteraction) {
        var previousTop = 0
        var stableSince = 0L
        compose.waitUntil(12_000) {
            var keyboardTop = 0
            onView(isRoot()).inRoot(isDialog()).check { view, failure ->
                if (failure != null) throw failure
                val decor = checkNotNull(view).rootView
                val ime = WindowInsetsCompat.Type.ime()
                val insets = ViewCompat.getRootWindowInsets(decor)
                if (decor.hasWindowFocus() && insets != null && insets.isVisible(ime) && insets.getInsets(ime).bottom > 0) {
                    keyboardTop = decor.height - insets.getInsets(ime).bottom
                }
            }
            // A partially raised IME can briefly leave enough space for all actions.
            if (keyboardTop != previousTop) {
                previousTop = keyboardTop
                stableSince = SystemClock.elapsedRealtime()
            }
            keyboardTop > 0 && SystemClock.elapsedRealtime() - stableSince >= 250 && controls.all {
                val node = it.fetchSemanticsNode()
                val frame = node.boundsInWindow
                frame.height > 0f && frame.height + 1f >= node.size.height && frame.bottom <= keyboardTop + 1f
            }
        }
        controls.forEach { it.assertIsDisplayed() }
    }

    private fun checkAddressKeyboard() {
        val field = compose.onNodeWithContentDescription("Email")
        aboveKeyboard(field, compose.onNodeWithText("Continue"))
        field.assertIsFocused()
    }

    private fun checkCodeKeyboard(rejected: Boolean = false) {
        val field = compose.onNodeWithTag("onboarding.email.code")
        val resend = compose.onNodeWithText("Resend", substring = true)
        val change = compose.onNodeWithText("Use a different email")
        if (rejected) {
            aboveKeyboard(field, compose.onNodeWithText("Invalid code. Please try again."), resend, change)
        } else {
            aboveKeyboard(field, resend, change)
        }
        nativeCode().check { view, failure ->
            if (failure != null) throw failure
            val input = view as EditText
            assertTrue(input.isFocused && input.hasWindowFocus())
        }
    }

    @Test fun emailAddressAndContinueClearTheKeyboardWhileEditing() = launch("email") {
        checkAddressKeyboard()
        compose.onNodeWithContentDescription("Email").performTextReplacement("someone@example.com")
        compose.onNodeWithText("Continue").assertIsEnabled()
        checkAddressKeyboard()
    }

    @Test fun codeOpensWithTheKeyboardAndKeepsItAfterRejection() = launch("email-code") {
        compose.onNodeWithText("Enter the code we sent to someone@example.com.").assertIsDisplayed()
        checkCodeKeyboard()
        compose.onNodeWithText("Resend in 0:", substring = true).assertIsNotEnabled()
        nativeCode().perform(replaceText("FWT88N"))
        expectText("Invalid code. Please try again.")
        checkCodeKeyboard(rejected = true)
        nativeCode().check { view, failure ->
            if (failure != null) throw failure
            assertTrue((view as EditText).text.isEmpty())
        }
        nativeCode().perform(replaceText("Your code is 424 242"))
        expectText("Ghostty terminals on your phone, with smooth scrolling.")
    }

    @Test fun codeErrorGoesBackWithoutReopeningTheErrorOrCallingTheService() = launch("email-error") {
        checkCodeKeyboard(rejected = true)
        compose.onNodeWithText("Use a different email").performClick()
        checkAddressKeyboard()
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
        // The compact sheet may still be animating after it enters the semantics tree.
        expectText("What's your email?")
        compose.onNodeWithText("Continue").assertIsNotEnabled()
        checkAddressKeyboard()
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
        compose.onNodeWithText("Ghostty terminals on your phone, with smooth scrolling.").assertIsDisplayed()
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

    @Test fun introCaptionIsAboveItsScreenshot() = launch("setup") {
        val caption = compose.onNodeWithText(
            "Ghostty terminals on your phone, with smooth scrolling.",
        ).fetchSemanticsNode().boundsInRoot
        val screenshot = compose.onNodeWithTag("setup.intro.tour").fetchSemanticsNode().boundsInRoot
        assertTrue("caption should precede the screenshot", caption.bottom <= screenshot.top + 1f)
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
        // The compact sheet may still be animating after it enters the semantics tree.
        expectText("What's your email?")
    }
}
