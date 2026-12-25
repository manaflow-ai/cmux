package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveSessionTest {
    private val online = IdentityMac("m1", "Office", true, "team")
    private val offline = IdentityMac("m2", "Home", false, "team")
    private val both = setOf("m1", "m2")
    private val paging = setOf("list-workspaces-snapshot-v1", "workspace-list-delta-v1")

    @Test fun onlyApprovedDevicesAreEligibleAndSelectionSurvivesOutages() {
        val roster = listOf(offline, online)
        assertNull(chooseLiveMac(roster, emptySet(), null))
        assertEquals("m1", chooseLiveMac(roster, both, null))
        assertEquals("m2", chooseLiveMac(roster, both, "m2"))
        assertEquals("m1", chooseLiveMac(roster, setOf("m1"), "m2"))
    }

    @Test fun daemonAndResourceEnvelopesPreserveCallerData() {
        val args = JSONObject("""{"id":"original","machine":"specific","workspace":1}""")
        val command = LiveRpc.command("m1", "list-workspaces", args)
        assertEquals("m1", command.getString("id"))
        assertEquals("list-workspaces", command.getString("cmd"))
        assertEquals(1, command.getInt("workspace"))
        assertFalse(command.has("params"))
        val resource = LiveRpc.resource("r1", "sidebar.get", args, "key")
        assertEquals("cmux.protocol/2", resource.getString("protocol"))
        assertEquals("sidebar.get", resource.getString("operation"))
        assertEquals("key", resource.getString("idempotency_key"))
        assertEquals("specific", resource.getJSONObject("params").getString("machine"))
        assertEquals("current", resource.getJSONObject("params").getString("session"))
        assertEquals("original", args.getString("id"))
        assertFalse(args.has("session"))
        assertFalse(args.has("cmd"))
    }

    @Test fun rawMacErrorsNeverReachTheUser() {
        val line = JSONObject("""{"ok":false,"error":{"code":"unpaired","message":"Private content"}}""")
        val failure = assertThrows(LiveError::class.java) { LiveRpc.reply(line, "result") }
        assertEquals("unpaired", failure.code)
        assertFalse(failure.toString().contains("Private"))
        assertThrows(LiveError::class.java) { LiveRpc.reply(JSONObject("""{"data":{}}"""), "data") }
    }

    @Test fun legacyTerminalErrorMapsToOnlyTheKnownCode() {
        fun failure(reply: JSONObject) = assertThrows(LiveError::class.java) { LiveRpc.reply(reply, "data") }
        val reply = JSONObject().put("ok", false).put("error", "terminal_not_found: /private/path")
        assertEquals("terminal_not_found", failure(reply).code)
        assertFalse(failure(reply).toString().contains("private"))
        assertEquals("refused", failure(reply.put("error", "private")).code)
        assertEquals("offline", failure(reply.put("error", "terminal_not_found").put("error_code", "offline")).code)
    }

    @Test fun pagingUsesHostCursorAndCatchesUpBeforePublishing() = runBlocking {
        val tree = LiveTree("mac", paging)
        val requests = mutableListOf<JSONObject>()
        val replies = ArrayDeque(listOf(
            """{"snapshot":"s","next":1,"epoch":"e","seq":4,"generation":"g","registry_id":"r","workspaces":[{"id":1}]}""",
            """{"snapshot":"s","workspaces":[{"id":2}]}""",
            """{"delta":true,"epoch":"e","seq":6,"changed":[{"id":3}],"removed":[1],"order":[3,2]}""",
        ))
        val rows = tree.refresh {
            requests.add(it)
            JSONObject(replies.removeFirst())
        }
        assertTrue(requests[0].getBoolean("snapshot"))
        assertEquals("s", requests[1].getString("snapshot"))
        assertEquals(1, requests[1].getInt("after"))
        assertEquals(4, requests[2].getJSONObject("since").getInt("seq"))
        assertEquals(listOf(3, 2), rows.map { it.getInt("id") })
        assertTrue(rows.all { it.getString("macId") == "mac" && it.getString("generation") == "g" &&
            it.getString("registry_id") == "r" })
        val next = tree.refresh {
            assertEquals(6, it.getJSONObject("since").getInt("seq"))
            JSONObject("""{"delta":true,"epoch":"e","seq":7,"changed":[{"id":2,"name":"Renamed"}]}""")
        }
        assertEquals("Renamed", next.last().getString("name"))
        assertFalse(rows.last().has("name"))
    }

    @Test fun staleCursorOrMissingRowRecoversFromOneWholeRead() = runBlocking {
        val tree = LiveTree("mac", paging)
        tree.refresh { JSONObject("""{"epoch":"e","seq":3,"workspaces":[{"id":5}]}""") }
        for (bad in listOf(
            """{"delta":true,"epoch":"next","seq":5}""",
            """{"delta":true,"epoch":"e","seq":6,"order":[2,3]}""",
            """{"delta":true,"epoch":"e","seq":6,"order":[2,2]}""",
            """{"delta":true,"epoch":"e","seq":6,"changed":[{"id":2},{"id":2}]}""",
            """{"delta":true,"epoch":"e","seq":2}""",
            """{"since_stale":true}""",
        )) {
            var calls = 0
            val rows = tree.refresh { params ->
                if (++calls == 1) {
                    assertTrue(params.has("since"))
                    JSONObject(bad)
                } else {
                    assertTrue(params.getBoolean("snapshot"))
                    JSONObject("""{"epoch":"e","seq":4,"workspaces":[{"id":2}]}""")
                }
            }
            assertEquals(2, calls)
            assertEquals(2, rows.single().getInt("id"))
        }
    }

    @Test fun noCrossGenerationPageMergeOrLoopOnStalledPage() {
        val replies = ArrayDeque(listOf(
            """{"generation":"old","next":1,"workspaces":[{"id":1}]}""",
            """{"generation":"new","workspaces":[{"id":2}]}""",
            """{"generation":"new","workspaces":[{"id":3}]}""",
        ))
        val tree = LiveTree("mac", paging)
        val rows = runBlocking { tree.refresh { JSONObject(replies.removeFirst()) } }
        assertEquals(3, rows.single().getInt("id"))
        assertThrows(LiveError::class.java) {
            runBlocking { tree.refresh { JSONObject("""{"next":0,"workspaces":[]}""") } }
        }
    }
}
