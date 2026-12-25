package dev.cmux.android

import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.abs
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AppearanceAndNoticeDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, theme: String, verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        ActivityScenario.launch<MainActivity>(intent).use {
            compose.waitForIdle()
            verify()
        }
    }

    @Test fun inlinePickerChangesTheLauncherAndSurvivesRelaunch() {
        val original = LauncherIcons.selected(context)
        try {
            launch("appearance", "light") {
                compose.onNodeWithText("App Icon").performScrollTo().assertIsDisplayed()
                for (icon in LauncherIcon.entries) compose.onNodeWithTag(icon.testId).assertExists()
                compose.onNodeWithTag(LauncherIcon.Mono.testId).performScrollTo().performClick()
                compose.waitUntil(10_000) { LauncherIcons.selected(context) == LauncherIcon.Mono }
                compose.onNodeWithTag(LauncherIcon.Mono.testId).assertIsSelected()
                assertEquals(LauncherIcon.Mono.alias, context.packageManager.getLaunchIntentForPackage(context.packageName)?.component?.className)
            }
            launch("appearance", "dark") {
                compose.onNodeWithTag(LauncherIcon.Mono.testId).performScrollTo().assertIsSelected()
                compose.onNodeWithTag(LauncherIcon.Automatic.testId).performScrollTo().performClick()
                compose.waitUntil(10_000) { LauncherIcons.selected(context) == LauncherIcon.Automatic }
            }
        } finally {
            runBlocking { LauncherIcons.change(context, original) }
        }
    }

    @Test fun retryCentersOnWholeFailureMessageInBothThemes() {
        for (theme in listOf("dark", "light")) launch("workspaces-create-lost-link", theme) {
            compose.waitUntilAtLeastOneExists(hasTestTag("toast.action"), 15_000)
            fun bounds(tag: String) = compose.onNodeWithTag(tag, useUnmergedTree = true)
                .assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            val title = bounds("toast.title")
            val detail = bounds("toast.detail")
            val action = bounds("toast.action")
            assertTrue(detail.top >= title.bottom)
            assertTrue(abs(action.center.y - (title.top + detail.bottom) / 2f) <= with(compose.density) { 2.dp.toPx() })
            compose.onNodeWithTag("toast.action").performClick()
            compose.onNodeWithTag("workspace.create.notice").assertDoesNotExist()
        }
    }
}
