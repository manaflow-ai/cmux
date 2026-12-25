package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceDaemonSidebarTest {
    private val item = WsItem("project", "Project", "mac", "Mac", emptyList(), session = "registry", publicId = "ws_a")
    private val personal = JSONObject("""{
        "workspaces":[
           {"session_id":"other","workspace_key":"project","index":0,"group":"private"},
           {"session_id":"registry","workspace_key":"late","index":7},
           {"session_id":"registry","workspace_key":"project","index":5,"group":"live"}],
        "groups":[
           {"id":"private","name":"Other","color":"green"},
           {"id":"live","name":"Tests","color":"red","pinned":true}],
        "profiles":[
           {"id":"other-room","follows":["other"],"index":0},
           {"id":"last","follows":["registry"],"index":3},
           {"id":"first","follows":["registry"],"index":1}],
        "pins":[
           {"session_id":"other","workspace_key":"project","profile":"other-room"},
           {"session_id":"registry","workspace_key":"project","profile":"pinned-room"}]
    }""")

    @Test fun aPersonalRoomPinDoesNotPinAWorkspace() {
        val legacy = WorkspaceSidebar(null, personal, "registry")
        val row = legacy.decorate(item)
        assertFalse(row.pinned)
        assertEquals("Tests", row.group)
        assertEquals("live", row.groupId)
        assertTrue(legacy.groupPinned("live"))
        assertTrue(legacy.groupColored("live"))
        assertEquals("green", legacy.nextColor())
        assertEquals("first", legacy.room(null))
        assertEquals("pinned-room", legacy.room(item.id))
        assertThrows(LiveError::class.java) { legacy.groupId("registry", "Other") }
    }

    @Test fun documentWinsOverStaleGroupAndLegacyPin() {
        val doc = WorkspaceSidebar(JSONObject("""{"items":[
            {"id":"itm_g_live","section":"sec_m_registry","body":{"type":"group","name":"","color":"none"}},
            {"id":"itm_1","section":"sec_m_registry","order":"f1","body":{"type":"workspace",
                "ref":{"session_id":"registry","workspace_id":"ws_a"}}},
            {"id":"itm_2","section":"sec_m_registry","order":"A0","body":{"type":"workspace",
                "ref":{"session_id":"registry","workspace_id":"ws_b"}}},
            {"id":"itm_p","section":"sec_pinned","order":"A0","body":{"type":"workspace",
                "ref":{"session_id":"registry","workspace_id":"ws_pinned"}}}
        ]}"""), personal, "registry")
        val row = doc.decorate(item.copy(pinned = true))
        assertNull(row.group)
        assertFalse(row.pinned)
        assertTrue(doc.decorate(item.copy(publicId = "ws_pinned")).pinned)
        assertFalse(doc.groupColored("live"))
        assertEquals("live", doc.requireGroup("registry", "live", "Unnamed Group"))
        val other = row.copy(id = "late", publicId = "ws_b")
        assertEquals(listOf(other, row), doc.order(listOf(row, other)))
    }

    @Test fun legacyLayoutPinsUseSessionIdentityAndExcludeOtherMacs() {
        val layout = JSONObject("""{
            "sections":[{"id":"sec_pinned","items":[
                {"id":"pin-a","ref":{"kind":"workspace","value":"registry:ws_a"}},
                {"id":"pin-b","ref":{"kind":"workspace","value":"registry:ws_b"}},
                {"id":"foreign","ref":{"kind":"workspace","value":"other:ws_a"}}
            ]}]
        }""")
        val legacy = WorkspaceSidebar(null, personal, "registry", layout)
        assertTrue(legacy.decorate(item).pinned)
        assertEquals("pin-a", legacy.item(item)?.text("id"))
        assertFalse(legacy.decorate(item.copy(session = "other")).pinned)
        assertNull(legacy.item(item.copy(session = "other")))
        assertEquals(0, legacy.legacyPinMoveIndex(item, item.copy(id = "b", publicId = "ws_b"), after = false))
    }

    @Test fun malformedOrMismatchedLegacyLayoutDoesNotChangeRows() {
        val mismatched = JSONObject("""{
            "sections":[{"id":"sec_pinned","items":[
                {"id":"foreign","ref":{"kind":"workspace","value":"other:ws_a"}}
            ]}]
        }""")
        val legacy = WorkspaceSidebar(null, personal, "registry", mismatched)
        assertFalse(legacy.decorate(item).pinned)
        assertNull(legacy.item(item))
        assertNull(legacy.legacyPinMoveIndex(item, item.copy(id = "b", publicId = "ws_b"), after = true))
    }

    @Test fun documentDetectionKeepsLegacyLayoutOnFallbackPath() {
        val document = JSONObject("""{"revision":"r1","items":[],"sections":[]}""")
        val layout = JSONObject("""{"sections":[{"id":"sec_pinned","items":[]}]}""")
        assertTrue(document.isSidebarDocument())
        assertFalse(layout.isSidebarDocument())
        assertTrue(layout.isSidebarLayout())
    }

    @Test fun legacyLayoutProjectionPreservesMacPinOrderAndClearsMigratedFlags() {
        val first = item.copy(publicId = "ws_a", pinned = true)
        val second = item.copy(id = "second", publicId = "ws_b", pinned = true)
        val stale = item.copy(id = "stale", publicId = "ws_stale", pinned = true)
        val layout = JSONObject("""
            {"sections":[{"id":"sec_pinned","items":[
                {"id":"pin-b","ref":{"kind":"workspace","value":"registry:ws_b"}},
                {"id":"pin-a","ref":{"kind":"workspace","value":"registry:ws_a"}}
            ]}]}
        """)
        val document = JSONObject(legacyLayoutPlanDocument(layout, "registry", listOf(first, second, stale), null).decodeToString())
        val pins = (0 until document.getJSONArray("items").length()).mapNotNull { index ->
            document.getJSONArray("items").getJSONObject(index).takeIf { it.text("section") == "sec_pinned" }
        }.sortedBy { it.text("order") }
        assertEquals(listOf("ws_b", "ws_a"), pins.map {
            it.getJSONObject("body").getJSONObject("ref").getString("workspace_id")
        })
        assertTrue((0 until document.getJSONArray("items").length()).none { index ->
            val item = document.getJSONArray("items").getJSONObject(index)
            item.text("section") == "sec_pinned" && item.toString().contains("ws_stale")
        })
    }

    @Test fun placementCountsOtherRegistriesAndFollowsEachPreviousMove() {
        val legacy = WorkspaceSidebar(null, personal, "registry")
        val order = legacy.personalOrder.toMutableList()
        val first = "registry" to "project"
        val last = "registry" to "late"
        assertEquals(listOf("other" to "project", first, last), order)
        assertEquals(2, workspacePlace(order, first, last, after = true))
        assertEquals(listOf("other" to "project", last, first), order)
        assertEquals(1, workspacePlace(order, first, last, after = false))
        assertThrows(LiveError::class.java) { workspacePlace(order, first, "registry" to "missing", false) }
        assertEquals(listOf("other" to "project", first, last), order)
    }

    @Test fun readSkipsNewerNotificationsAndReusedSurfaceNumbers() {
        val marker = WsTab("7", "Test", "terminal", surface = "7", notification = 5, notificationAt = 123)
        val row = item.copy(tabs = listOf(marker), unread = true)
        fun ack(tab: WsTab) = workspaceAcknowledgments(row, row.copy(tabs = listOf(tab)))
        assertEquals(listOf(7L), ack(marker))
        assertTrue(ack(marker.copy(publicId = "replaced")).isEmpty())
        assertTrue(ack(marker.copy(notificationAt = 124)).isEmpty())
        assertTrue(ack(marker.copy(notification = null)).isEmpty())
        assertTrue(ack(marker.copy(notificationAt = null, notification = 6)).isEmpty())
        assertTrue(workspaceAcknowledgments(row, row.copy(generation = "new")).isEmpty())
        val noMarker = row.copy(tabs = listOf(marker.copy(notification = null, notificationAt = null)))
        assertEquals(listOf(7L), workspaceAcknowledgments(noMarker, noMarker))
        assertTrue(workspaceAcknowledgments(noMarker, row).isEmpty())
    }
    @Test fun closeGroupRejectsNewMembersReplacementsAndMovesBeforeAnyWrite() {
        val a = item.copy(group = "Build", groupId = "1")
        val b = a.copy(id = "b", publicId = "ws_b")
        val shown = listOf(a, b)
        fun resolve(now: List<WsItem>) = confirmedWorkspaceGroups(shown, now, "1", "Build", false)
        assertEquals(mapOf("1" to listOf(b, a)), resolve(listOf(b, a)))
        assertThrows(LiveError::class.java) { resolve(shown + b.copy(id = "c")) }
        assertThrows(LiveError::class.java) { resolve(listOf(a)) }
        assertThrows(LiveError::class.java) { resolve(listOf(a, b.copy(generation = "new"))) }
        assertThrows(LiveError::class.java) { resolve(listOf(a, b.copy(groupId = "2"))) }
        assertThrows(LiveError::class.java) { resolve(listOf(a, b.copy(session = "other"))) }
    }

    @Test fun closeOnlyTheConfirmedGroupsWhenNamesRepeat() {
        val first = item.copy(group = "Build", groupId = "1")
        val duplicate = first.copy(id = "other", groupId = "2")
        val third = first.copy(id = "ship", group = "Ship", groupId = "3")
        val loose = item.copy(id = "loose")
        val shown = listOf(first, duplicate, third, loose)
        assertEquals(mapOf("1" to listOf(first)), confirmedWorkspaceGroups(shown, shown, "1", "Build", false))
        val new = third.copy(id = "late", group = "New", groupId = "4")
        val others = confirmedWorkspaceGroups(shown, shown + new, "1", "Build", true)
        assertEquals(mapOf("3" to listOf(third)), others)
    }
}
