package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Only demo scenes and a local fake sender. No invitations leave this test. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TeamInvitationDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val previousTeam = prefs.getString("activeTeam", null)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            prefs.edit().putString("activeTeam", "demo").apply()
            ActivityScenario.launch<MainActivity>(intent).use { activity ->
                ui.waitForIdle()
                body(activity)
            }
        } finally {
            prefs.edit().putString("tab", previousTab).putString("activeTeam", previousTeam).apply()
        }
    }

    @Test fun teamActionsRespectPersonalSpaceAndDoNotSwitchTheSelectedTeam() = launch("sidebar") {
        val selected = ui.onNodeWithText("Manaflow")
        selected.assertIsSelected()
        ui.onNodeWithTag("sidebar.invite").performClick()
        ui.onNodeWithTag("team.invitation.email").assertDoesNotExist()
        ui.onNodeWithText("Build Fleet").performScrollTo().performTouchInput { longClick() }
        ui.onNodeWithTag("sidebar.team.invite").assertIsDisplayed().performClick()
        ui.onNodeWithTag("team.invitation.email").assertDoesNotExist()
        selected.assertIsSelected()
        ui.onNodeWithText("Personal").performScrollTo().performTouchInput { longClick() }
        ui.onNodeWithText(context.getString(R.string.team_copy_name)).assertIsDisplayed()
        ui.onNodeWithText(context.getString(R.string.team_appearance_action)).assertIsDisplayed()
        ui.onNodeWithTag("sidebar.team.invite").assertDoesNotExist()
    }

    @Test fun settingsCannotSendMailForADemoTeam() = launch("settings-team") {
        ui.onNodeWithText(context.getString(R.string.team_invite_action)).performScrollTo().performClick()
        ui.onNodeWithTag("team.invitation.email").assertDoesNotExist()
        ui.onNodeWithTag("team.invitation.send").assertDoesNotExist()
    }

    @Test fun liveFormValidatesKeepsFailedDraftAndBlocksDuplicateSends() = launch("sidebar") { host ->
        val posted = mutableListOf<String>()
        val finish = CompletableDeferred<Unit>()
        val showing = mutableStateOf(true)
        host.onActivity { activity ->
            activity.setContent {
                MaterialTheme {
                    if (showing.value) {
                        TeamInvitationEmail("Other team", dismiss = { showing.value = false }) { address ->
                            posted.add(address)
                            if (posted.size == 1) throw IdentityError("Refused")
                            finish.await()
                        }
                    }
                }
            }
        }
        val field = ui.onNodeWithTag("team.invitation.email")
        val send = ui.onNodeWithTag("team.invitation.send")
        ui.onNodeWithText(context.getString(R.string.team_invite_to, "Other team")).assertIsDisplayed()
        send.assertIsNotEnabled()
        field.performTextReplacement("invalid")
        send.performClick()
        ui.onNodeWithTag("team.invitation.error").assertExists()
        ui.runOnIdle { assertEquals(0, posted.size) }
        field.performTextReplacement("member@example.org")
        send.performClick()
        ui.onNodeWithTag("team.invitation.error").assertExists()
        field.assertTextContains("member@example.org")
        send.performClick().assertIsNotEnabled()
        field.assertIsNotEnabled()
        ui.runOnIdle {
            assertEquals(listOf("member@example.org", "member@example.org"), posted)
            finish.complete(Unit)
        }
        ui.onNodeWithTag("team.invitation.email").assertDoesNotExist()
    }
}
