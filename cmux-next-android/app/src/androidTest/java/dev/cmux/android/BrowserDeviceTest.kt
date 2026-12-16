package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.abs
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** These scenes load only in-memory content and leave real profiles untouched. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class BrowserDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val demo get() = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    private fun launch(scene: String, body: () -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        ActivityScenario.launch<MainActivity>(intent).use {
            compose.waitUntilAtLeastOneExists(hasTestTag("browser.bottomRow"), 10_000)
            body()
        }
    }

    @Test fun bottomRowStaysAlignedAcrossAppearances() {
        val old = demo.getString("appearance", null)
        try {
            for (appearance in listOf("light", "dark")) {
                demo.edit().putString("appearance", appearance).apply()
                launch("browser") {
                    compose.waitUntilAtLeastOneExists(hasContentDescription("Reload"), 10_000)
                    val center = compose.onNodeWithTag("browser.bottomRow").fetchSemanticsNode().boundsInRoot.center.y
                    for (label in listOf("Page Back", "Page Forward", "Page Menu", "Reload")) {
                        val button = compose.onNodeWithContentDescription(label).assertIsDisplayed()
                        assertTrue(label, abs(button.fetchSemanticsNode().boundsInRoot.center.y - center) <= 2f)
                    }
                    val host = compose.onNodeWithText("localhost").assertIsDisplayed()
                    assertTrue(abs(host.fetchSemanticsNode().boundsInRoot.center.y - center) <= 2f)
                }
            }
        } finally {
            demo.edit().putString("appearance", old).apply()
        }
    }

    @Test fun addressFindAndHistoryReturnToTheSamePage() = launch("browser") {
        compose.onNodeWithText("localhost").performClick()
        compose.onNodeWithContentDescription("Search or enter address").performTextReplacement("cmux.app")
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("localhost").assertIsDisplayed()
        compose.onNodeWithContentDescription("Page Menu").performClick()
        compose.onNodeWithText("Find on Page").performClick()
        compose.onNodeWithContentDescription("Find on Page").performTextInput("sample")
        compose.onNodeWithContentDescription("Next result").performClick()
        compose.onNodeWithContentDescription("Previous result").performClick()
        compose.onNodeWithText("Done").performClick()
        compose.onNodeWithContentDescription("Page Menu").performClick()
        compose.onNodeWithText("History").performClick()
        compose.onNodeWithText("Done").performClick()
        compose.onNodeWithText("localhost").assertIsDisplayed()
    }

    @Test fun cancelMacSignInStaysInTheAndroidTab() = launch("browser-signin") {
        compose.onNodeWithText("share cookies and site data for example.org", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Always Allow").assertDoesNotExist()
        compose.onNodeWithText("example.org").assertIsDisplayed()
        for (choice in listOf("Allow", "Always Allow", "Don’t Allow")) {
            compose.onNodeWithContentDescription("Page Menu").performClick()
            compose.onNodeWithText("Use Mac Sign-in").performClick()
            compose.onNodeWithText(choice).performClick()
            compose.onNodeWithText("example.org").assertIsDisplayed()
        }
    }

    @Test fun localhostAccessRequiresConsentForTheShownPort() = launch("browser-localhost-consent") {
        compose.onNodeWithText("port 3000", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Mirror from Mac").assertIsDisplayed()
        compose.onNode(hasText("Preview") and hasAnyAncestor(isDialog())).assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("localhost is on the Mac").assertIsDisplayed()
    }

    @Test fun disabledSharingNoticeCanBeDismissedWithoutLeavingAndroid() = launch("browser-signin-disabled") {
        val text = "Sharing cookies and site data is off on this Mac."
        compose.onNodeWithText(text).performClick()
        compose.onNodeWithText(text).assertDoesNotExist()
        compose.onNodeWithText("example.org").assertIsDisplayed()
    }

    @Test fun localhostDownOffersRetryAndMirror() = launch("browser-localhost-down") {
        compose.onNodeWithText("development server is running on the Mac", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Mirror from Mac").assertIsDisplayed()
        compose.onNodeWithText("Try Again").performClick()
        compose.onNodeWithText("Try Again").assertDoesNotExist()
        compose.onNodeWithText("localhost").assertIsDisplayed()
    }

    @Test fun retryRestoresTheOfflinePreview() = launch("browser-error") {
        compose.onNodeWithText("This device can’t reach localhost").assertIsDisplayed()
        compose.onNodeWithText("Try Again").performClick()
        compose.onNodeWithText("This device can’t reach localhost").assertDoesNotExist()
        compose.onNodeWithTag("browser.webView").assertIsDisplayed()
    }

    @Test fun inwardPinchAtMinimumZoomOpensTheGrid() = launch("browser") {
        compose.waitUntilAtLeastOneExists(hasContentDescription("Reload"), 10_000)
        compose.onNodeWithTag("browser.webView").performTouchInput {
            val span = width * .34f
            pinch(
                start0 = center - Offset(span, 0f), end0 = center - Offset(span * .35f, 0f),
                start1 = center + Offset(span, 0f), end1 = center + Offset(span * .35f, 0f),
                durationMillis = 300,
            )
        }
        compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 5_000)
        compose.onNodeWithTag("workspace.tabs.grid").assertIsDisplayed()
    }
}
