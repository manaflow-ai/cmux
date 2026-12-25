package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceArrangementParityTest {
    private val mac = WorkspaceDemo.macs.first()
    private fun row(id: String) = WsItem(id, id, mac.id, mac.name, emptyList(), session = "r", publicId = "ws_$id")

    @Test fun bandOnlyMacDoesNotFallBackToItsOldPersonalGroup() {
        val personal = JSONObject("""{
            "workspaces":[{"session_id":"r","workspace_key":"first","group":"old","index":0}],
            "groups":[{"id":"old","name":"Old"}]
        }""")
        val doc = WorkspaceSidebar(JSONObject("""{"items":[
            {"id":"first","section":"sec_pinned","order":"Y","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_first"}}},
            {"id":"second","section":"sec_pinned","order":"X","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_second"}}}
        ]}"""), personal, "r")
        val pins = listOf(row("first"), row("second")).map(doc::decorate).workspaceMenuOrder()
        assertEquals(listOf("second", "first"), pins.map { it.id })
        assertTrue(pins.all { it.pinned && it.group == null })
    }

    @Test fun onlyRootPinsMoveInTheBandAndGroupPinsHonorInheritedArchive() {
        val document = WorkspaceSidebar(JSONObject("""{"result":{"items":[
            {"id":"z","section":"sec_pinned","order":"U","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_z"}}},
            {"id":"a","section":"sec_pinned","order":"U","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_a"}}},
            {"id":"itm_g_launch","section":"sec_pinned","order":"Z","body":{"type":"group","name":"Launch"}},
            {"id":"member","section":"sec_pinned","parent":"itm_g_launch","order":"0","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_member"}}},
            {"id":"itm_g_foreign","section":"sec_pinned","order":"A","body":{"type":"group","name":"Other"}},
            {"id":"other","section":"sec_pinned","parent":"itm_g_foreign","order":"G","body":{"type":"workspace","ref":{"session_id":"another","workspace_id":"ws_member"}}},
            {"id":"itm_g_ship","section":"sec_m_r","order":"X","body":{"type":"group","name":"Ship"}},
            {"id":"ship","section":"sec_m_r","order":"E","parent":"itm_g_ship","extra":{"pinned":true},"body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_ship"}}},
            {"id":"itm_g_closed","section":"sec_m_r","order":"Y","extra":{"archived":true},"body":{"type":"group","name":"Archived"}},
            {"id":"itm_g_nested","section":"sec_m_r","order":"N","parent":"itm_g_closed","body":{"type":"group","name":"Child"}},
            {"id":"nested","section":"sec_m_r","order":"A","parent":"itm_g_nested","extra":{"pinned":true},"body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_nested"}}},
            {"id":"loose","section":"sec_m_r","order":"0","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_loose"}}}
        ]}}"""), registry = "r")
        val input = listOf("z", "unplaced", "ship", "nested", "loose", "member", "a").map {
            document.decorate(row(it).copy(pinned = true))
        }
        val order = input.workspaceMenuOrder()
        assertEquals(listOf("a", "z", "member", "loose", "ship", "nested", "unplaced"), order.map { it.id })
        assertEquals(order, document.order(input))
        assertEquals(listOf("a", "z"), workspaceContainer(order, order.first()).map { it.id })
        assertEquals("Launch", order[2].group)
        assertFalse(order[2].pinnedAnywhere)
        assertTrue(document.groupPinned("launch"))
        assertThrows(LiveError::class.java) { document.requireGroup("r", "foreign", "Other") }
        assertEquals("ship", order[4].groupId)
        assertTrue(order[4].pinnedInGroup)
        assertFalse(order[4].pinned)
        assertEquals("nested", order[5].groupId)
        assertTrue(order[5].archived)
        assertFalse(order[5].pinnedAnywhere)
    }

    @Test fun repeatMovesPreserveUnplacedAndOtherContainers() {
        val source = WorkspaceSource("demo", true)
        val loose = listOf(row("first"), row("second"), row("third"))
        val waiting = row("waiting").copy(waiting = true)
        val group = row("group").copy(group = "Build")
        val pin = row("pin").copy(pinned = true)
        val other = row("other").copy(macId = "foreign")
        source.rows = listOf(loose[0], group, loose[1], waiting, other, pin, loose[2])
        val initial = source.rows
        fun move(id: String, value: String) = source.applyDemoAction("move", value, row(id), mac, null)
        move("third", "up")
        assertEquals(listOf("first", "group", "third", "waiting", "other", "pin", "second"), source.rows.map { it.id })
        move("third", "down")
        assertEquals(initial, source.rows)
        move("first", "below:group")
        assertEquals(initial, source.rows)
        assertEquals(listOf(loose[0]), workspaceNeighbors(loose, 1, true))
        assertEquals(listOf(loose[2]), workspaceNeighbors(loose, 1, false))
    }

    @Test fun duplicateNamesUseIdsAndGroupPinsNeverBecomeBandPins() {
        val first = row("one").copy(group = "Build", groupId = "1")
        val second = row("two").copy(group = "Build", groupId = "2")
        val empty = WsSection("empty", "Ship", emptyList(), group = "Ship", groupId = "3", macId = mac.id)
        val choices = workspaceGroupChoices(listOf(first, second), listOf(empty), null)
        assertEquals(listOf("3", "1", "2"), choices.map { it.id })
        assertEquals(listOf(first), workspaceContainer(listOf(first, second), first))
        val source = WorkspaceSource("demo", true)
        source.rows = listOf(first.copy(archived = true))
        source.applyDemoAction("pin", "", first, mac, null)
        val pinned = source.rows.single()
        assertTrue(pinned.pinnedInGroup)
        assertFalse(pinned.pinned)
        assertFalse(pinned.archived)
        source.applyDemoAction("unpin", "", pinned, mac, null)
        assertEquals(first, source.rows.single())
        source.applyDemoAction("group-move", "", first, mac, null)
        assertNull(source.rows.single().group)
        assertNull(source.rows.single().groupId)
    }

    @Test fun openingOnThisDeviceAndExplicitMarksShareTheRowState() = runBlocking {
        val reads = WorkspaceReadState()
        val old = row("same").copy(unread = true, lastActivityAt = 50L)
        assertTrue(reads.showsUnread(old))
        reads.open(old, 50L)
        assertFalse(reads.showsUnread(old))
        assertTrue(reads.showsUnread(old.copy(lastActivityAt = 51L)))
        assertTrue(reads.showsUnread(old.copy(macId = "other")))
        assertTrue(reads.showsUnread(old.copy(generation = "new")))
        reads.mark(old, true) { assertTrue(reads.showsUnread(old.copy(unread = false))) }
        assertTrue(reads.showsUnread(old))
        reads.mark(old, false, 60L) { assertFalse(reads.showsUnread(old)) }
        assertFalse(reads.showsUnread(old))
        val refused = runCatching { reads.mark(old, true) { throw LiveError("refused") } }
        assertTrue(refused.isFailure)
        assertFalse(reads.showsUnread(old))
        reads.mark(old, true) { reads.open(old, 70L) }
        assertFalse(reads.showsUnread(old))
        reads.forget(old)
        assertTrue(reads.showsUnread(old))
    }
}
