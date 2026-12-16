package dev.cmux.android

import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import androidx.activity.compose.setContent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import kotlinx.coroutines.awaitCancellation
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** FlowSuite shell-attaches-live-on-cold-launch. No account, network or Mac is required. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class LiveColdLaunchDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    @Test fun lateSessionReplacesOfflineWorkspaceAndSurvivesShellRebuild() {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val name = "cold-launch-${UUID.randomUUID()}"
        val prefs = app.getSharedPreferences(name, Context.MODE_PRIVATE)
        val isolated = object : ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getSharedPreferences(name: String, mode: Int): SharedPreferences = prefs
        }
        val identity = IdentityService(isolated)
        val demo = mutableStateOf(true)
        val linkSequence = mutableIntStateOf(0)
        val starts = mutableListOf<LiveSession>()
        val stops = mutableListOf<LiveSession>()
        lateinit var session: LiveSession
        lateinit var workspace: WorkspaceSource

        // Enter the offline welcome screen before installing the controlled session runner.
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "welcome")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                scenario.onActivity { activity ->
                    activity.setContent {
                        CompositionLocalProvider(
                            LocalDemo provides demo.value,
                            LocalIdentity provides identity,
                            LocalPrefs provides prefs,
                        ) {
                            LiveProvider(runSession = { live ->
                                starts.add(live)
                                try {
                                    awaitCancellation()
                                } finally {
                                    stops.add(live)
                                }
                            }) {
                                // AppRoot replaces the shell on a new link, keeping its session.
                                key(linkSequence.intValue) {
                                    WorkspaceProvider {
                                        val current = LocalLive.current
                                        val source = workspaceSource()
                                        SideEffect {
                                            session = current
                                            workspace = source
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                val offline = ui.runOnIdle {
                    assertTrue(starts.isEmpty())
                    assertTrue(workspace.demo)
                    assertTrue(workspace.rows.isNotEmpty())
                    demo.value = false
                    session to workspace
                }
                val attached = ui.runOnIdle {
                    assertNotSame(offline.first, session)
                    assertNotSame(offline.second, workspace)
                    assertSame(session, starts.single())
                    assertFalse(workspace.demo)
                    assertTrue(workspace.rows.isEmpty())
                    assertTrue(workspace.loading)
                    linkSequence.intValue++
                    session to workspace
                }
                ui.runOnIdle {
                    assertNotSame(attached.second, workspace)
                    assertSame(attached.first, session)
                    assertSame(session, starts.single())
                    assertTrue(stops.isEmpty())
                    assertFalse(workspace.demo)
                    demo.value = true
                }
                ui.runOnIdle {
                    assertSame(attached.first, stops.single())
                    assertNotSame(session, attached.first)
                    assertTrue(workspace.demo)
                    assertEquals(1, starts.size)
                }
            }
        } finally {
            app.deleteSharedPreferences(name)
        }
    }
}
