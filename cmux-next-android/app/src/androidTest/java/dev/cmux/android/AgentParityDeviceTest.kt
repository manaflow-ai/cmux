package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentParityDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, block: () -> Unit) {
        check(BuildConfig.DEBUG)
        val demo = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = demo.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { block() }
        } finally {
            demo.edit().putString("tab", previous).apply()
        }
    }

    @Test fun demoPermissionsRevokeRequiresConfirmationAndRefreshes() = launch("agent-permissions-sheet") {
        ui.waitUntilAtLeastOneExists(hasText("Allow for This Chat"), 12_000)
        ui.onNodeWithText("On").assertIsDisplayed()
        ui.onNodeWithText("Revoke Chat Permission").performScrollTo().performClick()
        ui.onNodeWithText("Revoke Allow for This Chat?").assertIsDisplayed()
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithText("On").assertIsDisplayed()
        ui.onNodeWithText("Revoke Chat Permission").performClick()
        ui.onNodeWithText("Revoke").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Off"), 4_000)
        ui.onNodeWithText("Refresh Permissions").performScrollTo().performClick()
        ui.onNodeWithText("Off").assertIsDisplayed()
        ui.onNodeWithText("Revoke Chat Permission").assertDoesNotExist()
        ui.onNodeWithText("Done").performScrollTo().performClick()
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }

    @Test fun demoHandoffRequiresCheckpointAttestationAndReviewedSummary() = launch("agent-handoff-sheet") {
        ui.waitUntilAtLeastOneExists(hasTestTag("handoff.target.codex"), 12_000)
        ui.onNodeWithTag("handoff.target.gemini").assertIsNotEnabled()
            .assertTextContains("Not installed in the demo")
        ui.onNodeWithTag("handoff.target.codex").performClick()
        ui.onNodeWithText("Carried context").assertIsDisplayed()
        val start = ui.onNodeWithTag("handoff.start").assertIsNotEnabled()
        ui.onNodeWithTag("handoff.checkpoint").performScrollTo().performTextReplacement("stash@{0}")
        start.assertIsNotEnabled()
        ui.onNodeWithTag("handoff.attest").performScrollTo().performClick()
        start.assertIsEnabled()
        val capsule = ui.onNodeWithTag("handoff.capsule").performScrollTo()
        capsule.performTextReplacement("")
        start.assertIsNotEnabled()
        capsule.performTextReplacement("Reviewed summary")
        start.assertIsEnabled().performClick()
        ui.onNodeWithText("Demo continuation reviewed. No Mac session was started.").assertIsDisplayed()
        ui.onNodeWithText("Done").performClick()
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }

    @Test fun demoHandoffCanDiscardWithoutStarting() = launch("agent-handoff-sheet") {
        ui.waitUntilAtLeastOneExists(hasTestTag("handoff.target.codex"), 12_000)
        ui.onNodeWithTag("handoff.target.codex").performClick()
        ui.onNodeWithText("Discard").performClick()
        ui.onNodeWithTag("handoff.start").assertDoesNotExist()
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }

    @Test fun demoInspectorMoreClearsOnlyTheJournal() = launch("agent-event-inspector-more") {
        ui.waitUntilAtLeastOneExists(hasText("Copy as JSON Lines"), 12_000)
        ui.onNodeWithText("Copy as JSON Lines").assertIsEnabled()
        ui.onNodeWithText("Clear").assertIsEnabled().performClick()
        ui.waitUntilAtLeastOneExists(hasText("No events yet"), 4_000)
        ui.onNodeWithTag("chat.inspector.count").assertTextEquals("0 events")
        ui.onNodeWithTag("chat.inspector.back").performClick()
        ui.onNodeWithTag("agent.transcript").assertIsDisplayed()
    }
}
