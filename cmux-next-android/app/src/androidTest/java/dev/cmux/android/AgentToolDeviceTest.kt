package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Exercise the production projection and Compose row without opening a live session. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AgentToolDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val visible = mutableStateOf<AgentRow?>(null)
    private val actions = mutableListOf<AgentAction>()

    private fun render(row: AgentRow, checkUi: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "agent")
        }
        visible.value = row
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                scenario.onActivity { activity ->
                    activity.setContent {
                        CompositionLocalProvider(LocalDemo provides true, LocalPrefs provides prefs) {
                            MaterialTheme {
                                Surface(Modifier.fillMaxSize().safeDrawingPadding()) {
                                    AgentMessage(
                                        row = requireNotNull(visible.value), query = "", bookmarked = false, reply = null,
                                        act = { actions.add(it) }, answer = {},
                                    )
                                }
                            }
                        }
                    }
                }
                compose.waitForIdle()
                checkUi()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }

    private fun AgentRecords.update(body: String) {
        append(JSONObject("""{"dir":"in","msg":{"params":{"update":$body}}}"""))
    }

    @Test fun backgroundNoticeOpensAndClosesAnAcknowledgement() {
        val records = AgentRecords()
        records.append(JSONObject("""{"dir":"mux","kind":"user_message","msg":{
            "turnId":"b","promptId":"bg-done-1","text":"[notice from acpmux] Raw command tail",
            "_meta":{"provenance":{"kind":"notice","bgTaskId":"1","bgTaskDescription":"Run the link bench",
                "notice":{"title":"Run the link bench (exit 0)","outcome":"finished"}}}
        }}"""))
        val title = "Background task finished: Run the link bench"
        render(records.rows.single()) {
            compose.onNodeWithText(title).assertIsDisplayed()
            compose.onNodeWithText("Raw command tail", substring = true).assertDoesNotExist()
            records.append(JSONObject("""{"dir":"mux","kind":"turn_started","msg":{"turnId":"b"}}"""))
            records.update("""{"sessionUpdate":"agent_message_chunk","content":{"text":"Noted."}}""")
            compose.runOnIdle { visible.value = records.rows.single() }
            compose.onNodeWithText("Noted.").assertDoesNotExist()
            records.append(JSONObject("""{"dir":"mux","kind":"turn_result","msg":{"turnId":"b","status":"completed"}}"""))
            compose.runOnIdle { visible.value = records.rows.single() }
            compose.onNodeWithText(title).performClick()
            compose.onNodeWithText("Noted.").assertIsDisplayed()
            compose.onNodeWithText(title).performClick()
            compose.onNodeWithText("Noted.").assertDoesNotExist()
        }
    }

    @Test fun expandedCommandsShowCodexTerminalAndEmptyOutputs() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"tool_call","title":"Check file","toolCallId":"c",
            "rawInput":{"command":["sh","-lc","cat missing"]},"rawOutput":{"formatted_output":"No such file or directory"}}""")
        records.update("""{"sessionUpdate":"tool_call","title":"Inspect","toolCallId":"p",
            "_meta":{"terminal_output":{"data":"first\n"}}}""")
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"p","_meta":{"terminal_output":{"data":"second"}}}""")
        records.update("""{"sessionUpdate":"tool_call","title":"No printing","toolCallId":"e",
            "rawInput":{"command":"true"},"status":"completed"}""")
        val rows = records.rows
        render(rows[0]) {
            compose.onNodeWithText("No such file or directory", substring = true).assertDoesNotExist()
            compose.onNodeWithText("Check file").performClick()
            compose.onNodeWithText("cat missing", substring = true).assertIsDisplayed()
            compose.onNodeWithText("No such file or directory", substring = true).assertIsDisplayed()
            compose.onNodeWithText("Full output").performClick()
            compose.runOnIdle {
                assertEquals(listOf(AgentAction.VIEW), actions)
                visible.value = rows[1]
            }
            compose.onNodeWithText("Inspect").performClick()
            compose.onNodeWithText("first\nsecond", substring = true).assertIsDisplayed()
            compose.runOnIdle { visible.value = rows[2] }
            compose.onNodeWithText("No printing").performClick()
            compose.onNodeWithText("No output", substring = true).assertIsDisplayed()
            compose.onNodeWithText("Full output").assertDoesNotExist()
        }
    }

    private fun png(color: Int): String {
        val bitmap = Bitmap.createBitmap(64, 40, Bitmap.Config.ARGB_8888)
        return try {
            bitmap.eraseColor(color)
            val stream = ByteArrayOutputStream()
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream))
            Base64.getEncoder().encodeToString(stream.toByteArray())
        } finally {
            bitmap.recycle()
        }
    }

    private fun awaitImage(label: String): SemanticsNodeInteraction {
        compose.waitUntil(timeoutMillis = 5_000) {
            compose.onAllNodesWithContentDescription(label).fetchSemanticsNodes().size == 1
        }
        return compose.onNodeWithContentDescription(label).assertIsDisplayed()
    }

    @Test fun imagesOpenAsAFullScreenPreview() {
        val records = AgentRecords()
        val first = png(Color.BLUE)
        val second = png(Color.MAGENTA)
        records.update("""{"sessionUpdate":"tool_call","title":"Read preview","kind":"read","toolCallId":"i","content":[
            {"type":"image","mimeType":"image/png","data":"$first"},
            {"type":"content","content":{"type":"image","mimeType":"image/png","data":"$second"}}
        ]}""")
        render(records.rows.single()) {
            awaitImage("Tool image 1")
            compose.onNodeWithContentDescription("Tool image 2").assertDoesNotExist()
            compose.onNodeWithText("Read preview").performClick()
            awaitImage("Tool image 2")
            compose.onNodeWithText("No output", substring = true).assertDoesNotExist()
            awaitImage("Tool image 1").performClick()
            awaitImage("Close tool image").performClick()
            compose.onNodeWithContentDescription("Close tool image").assertDoesNotExist()
            awaitImage("Tool image 2")
        }
    }

    @Test fun subagentTaskOpensTheChild() {
        val records = AgentRecords()
        records.append(JSONObject("""{"dir":"in","msg":{"params":{
            "_meta":{"acpmux":{"subagents":[{"id":"a","name":"Dialer","task":"Test reconnect","state":"running"}],"subagent":"a"}},
            "update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Passed both."}}
        }}}"""))
        val row = records.rows.single()
        assertEquals("Passed both.", row.childRows.single().text)
        render(row) {
            compose.onNodeWithText("Dialer").performClick()
            compose.onNodeWithText("Test reconnect", substring = true).assertIsDisplayed()
            compose.onNodeWithText("Open subagent").performClick()
            compose.runOnIdle { assertEquals(listOf(AgentAction.VIEW), actions) }
        }
    }
}
