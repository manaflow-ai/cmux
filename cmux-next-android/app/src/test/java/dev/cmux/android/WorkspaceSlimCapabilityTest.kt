package dev.cmux.android

import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceSlimCapabilityTest {
    @Test fun autoAdvertisesBothSlimShapesAndTheirSafeDependencies() {
        val names = WorkspaceListCapabilities.forSettings(null, null)
        assertTrue(names.containsAll(listOf(
            WorkspaceListCapabilities.OMIT_EMPTY,
            WorkspaceListCapabilities.SLIM_V1,
            WorkspaceListCapabilities.SLIM_V2,
            WorkspaceListCapabilities.TERMINAL_BY_TAB,
            WorkspaceListCapabilities.LIMIT,
            WorkspaceListCapabilities.PAGE,
            WorkspaceListCapabilities.SNAPSHOT,
        )))
        assertFalse(names.contains("list-workspaces-row-digest-v1"))
        assertFalse(names.contains("list-workspaces-have-v1"))
    }

    @Test fun developerSwitchesSelectTheSameShapesAsIos() {
        val v1 = WorkspaceListCapabilities.forSettings("auto", "v1")
        assertTrue(v1.contains(WorkspaceListCapabilities.OMIT_EMPTY))
        assertTrue(v1.contains(WorkspaceListCapabilities.SLIM_V1))
        assertFalse(v1.contains(WorkspaceListCapabilities.SLIM_V2))
        assertFalse(v1.contains(WorkspaceListCapabilities.TERMINAL_BY_TAB))

        val off = WorkspaceListCapabilities.forSettings("off", "off")
        assertFalse(off.contains(WorkspaceListCapabilities.OMIT_EMPTY))
        assertFalse(off.contains(WorkspaceListCapabilities.SLIM_V1))
        assertFalse(off.contains(WorkspaceListCapabilities.SLIM_V2))
        assertFalse(off.contains(WorkspaceListCapabilities.TERMINAL_BY_TAB))
        assertTrue(off.contains(WorkspaceListCapabilities.SNAPSHOT))
    }

    @Test fun infoUsesTheRequestedWorkspaceShapeWithoutAdvertisingHeldRows() {
        val info = LiveRpc.info("phone", "Android fixture", WorkspaceListCapabilities.forSettings("off", "v1"))
        val capabilities = info.getJSONArray("capabilities")
        val values = (0 until capabilities.length()).map(capabilities::getString)
        assertTrue(values.contains(WorkspaceListCapabilities.SLIM_V1))
        assertFalse(values.contains(WorkspaceListCapabilities.SLIM_V2))
        assertFalse(values.contains(WorkspaceListCapabilities.OMIT_EMPTY))
        assertFalse(values.contains("list-workspaces-have-v1"))
    }

    @Test fun slimV2ResolvesAClosedTerminalByItsTabResource() = runBlocking {
        val raw = listOf(JSONObject("""{"screens":[{"panes":[{"id":4,"tabs":[
            {"surface":7,"kind":"pty","tab_resource_id":"tab_7"}
        ]}]}]}"""))
        val slots = workspaceSlots(raw)
        val incoming = Channel<ByteArray>(Channel.UNLIMITED)
        val daemon = LiveDaemon(LiveLines(
            read = { incoming.receive() },
            write = { bytes ->
                val request = JSONObject(bytes.decodeToString())
                incoming.send(JSONObject().put("id", request.getString("id")).put("ok", true)
                    .put("data", JSONObject().put("terminal_id", "term_7")
                        .put("terminal_incarnation", "inc_7").put("tabs", org.json.JSONArray().put("tab_7")))
                    .toString().plus("\n").encodeToByteArray())
            },
        ))
        val reader = launch { daemon.listen {} }
        try {
            assertEquals(mapOf("term_7" to "inc_7"), resolveClosingTerminals(daemon, slots, setOf(7L), true))
        } finally {
            reader.cancelAndJoin()
            incoming.close()
        }
    }
}
