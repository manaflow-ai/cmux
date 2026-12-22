package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Explicit demo scenes use a separate store. No live sign-in or device is required. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class SettingsDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val demo get() = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    private fun launch(scene: String, look: String? = null, body: () -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            if (look != null) putExtra("appearance", look)
        }
        ActivityScenario.launch<MainActivity>(intent).use {
            compose.waitForIdle()
            body()
        }
    }

    @Test fun demoAppearanceTracksWindowWithoutWritingAnOverrideToDisk() {
        val before = demo.getString("appearance", null)
        try {
            demo.edit().putString("appearance", "dark").apply()
            launch("appearance", "light") {
                compose.onNodeWithTag("settings.appearance.light").assertIsSelected()
                compose.runOnIdle { assertEquals("dark", demo.getString("appearance", null)) }
                compose.onNodeWithTag("settings.appearance.dark").performClick().assertIsSelected()
            }
        } finally {
            demo.edit().putString("appearance", before).apply()
        }
    }

    @Test fun selectedAppearancePersistsAcrossRelaunch() {
        val before = demo.getString("appearance", null)
        try {
            launch("settings") {
                compose.onNodeWithTag("settings.appearance").performScrollTo().performClick()
                compose.onNodeWithTag("settings.appearance.light").performClick().assertIsSelected()
                compose.onNodeWithTag("settings.appearance.dark").performClick().assertIsSelected()
                compose.runOnIdle { assertEquals("dark", demo.getString("appearance", null)) }
            }
            launch("appearance") {
                compose.onNodeWithTag("settings.appearance.dark").assertIsSelected()
                compose.onNodeWithTag("settings.appearance.system").performClick().assertIsSelected()
                compose.runOnIdle { assertEquals("system", demo.getString("appearance", null)) }
            }
        } finally {
            demo.edit().putString("appearance", before).apply()
        }
    }

    @Test fun searchPushesParentStackAndReturnsToTheSameQuery() = launch("settings") {
        compose.onNodeWithContentDescription("Search Settings").performTextInput("colour")
        compose.onNodeWithText("Accent color").performClick()
        compose.onNodeWithText("Blue").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithText("Theme").assertIsDisplayed()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithText("colour").assertIsDisplayed()
        compose.onNodeWithContentDescription("Clear search").performClick()
        compose.onNodeWithText("Aziz Albahar").assertIsDisplayed()
    }

    @Test fun cancelSignOutStaysInTheDemo() = launch("settings") {
        compose.onNodeWithText("Sign out").performScrollTo().performClick()
        compose.onNodeWithText("Sign out of cmux?").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Sign out of cmux?").assertDoesNotExist()
        compose.onNodeWithTag("settings.root").assertIsDisplayed()
    }

    @Test fun connectionSectionOrder() {
        launch("settings-transport-offline") {
            compose.onNodeWithText("Built-in (recommended)").assertIsDisplayed()
            compose.onNodeWithTag("settings.transport.status").assertDoesNotExist()
        }
        launch("settings-transport-two") {
            compose.onNodeWithText("Built-in (recommended)").performScrollTo()
            val ordered = listOf("Built-in (recommended)", "Performance", "Developer", "Status", "Direct LAN", "TURN relay", "Loss repair")
            val positions = ordered.map { compose.onNodeWithText(it).fetchSemanticsNode().positionInRoot.y }
            assertTrue(positions.toString(), positions.zipWithNext().all { (first, second) -> first < second })
            compose.onNodeWithText("Loss repair").performScrollTo().assertIsDisplayed()
        }
    }

    @Test fun settingsScrollSteady() {
        lateinit var workspace: WorkspaceSource
        var passes = 0
        SettingsScrollProbe.onDemoComposition = { workspace = it; passes++ }
        try {
            launch("settings") {
                val load = DeveloperLoad("Busy Mac", 84, 84, 3f)
                val rows = List(load.rows) { load.row(it) }
                fun traverse(top: String, bottom: String) {
                    val before = compose.runOnIdle { passes }
                    repeat(12) { tick ->
                        compose.runOnIdle {
                            workspace.rows = rows.mapIndexed { index, item -> item.copy(waiting = index <= tick) }
                        }
                        compose.onNodeWithText(if (tick % 2 == 0) bottom else top).performScrollTo().assertIsDisplayed()
                    }
                    val extra = compose.runOnIdle { passes } - before
                    assertTrue("Settings recomposed $extra times during scrolling", extra <= 6)
                }
                traverse("Aziz Albahar", "Sign out")
                compose.onNodeWithTag("settings.transport").performScrollTo().performClick()
                traverse("Built-in (recommended)", "Browser video on channel")
            }
        } finally {
            SettingsScrollProbe.onDemoComposition = null
        }
    }

    @Test fun browserSignInChoiceIsPerMacInDemo() {
        val key = "browserSignIns.studio"
        val before = demo.getString(key, null)
        val other = demo.getString("browserSignIns.book", null)
        val removed = demo.getStringSet("removedDemoMacs", null)?.toSet()
        try {
            demo.edit().remove("removedDemoMacs").apply()
            launch("settings-browser") {
                compose.onNodeWithText("Aziz’s Mac Studio").performScrollTo().performClick()
                compose.onNodeWithTag("settings.browser.signIns.choice.allow").performClick().assertIsSelected()
                compose.onNodeWithTag("settings.browser.signIns.choice.deny").performClick().assertIsSelected()
                compose.onNodeWithText("The demo has no saved browser data.").performScrollTo().assertIsDisplayed()
                compose.runOnIdle {
                    assertEquals("deny", demo.getString(key, null))
                    assertEquals(other, demo.getString("browserSignIns.book", null))
                }
                compose.onNodeWithContentDescription("Back").performClick()
                compose.onNodeWithText("Aziz’s Mac Studio").performScrollTo().assertIsDisplayed()
                compose.onNodeWithText("Remove All Sign-ins from Macs").performScrollTo().assertIsDisplayed()
            }
        } finally {
            demo.edit().putString(key, before).putStringSet("removedDemoMacs", removed).apply()
        }
    }
}
