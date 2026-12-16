package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** Exercise native list planning and UniFFI conversion on a packaged ABI. */
@RunWith(AndroidJUnit4::class)
class WorkspacePlanDeviceTest {
    private val rows = WorkspaceDemo.items.filterNot { it.offline }

    @Test fun nativeFrameTracksAttentionAndMacScope() = runBlocking {
        val other = rows.first().copy(macId = "other", waiting = false)
        WorkspacePlan(demo = true).use { plan ->
            val first = plan.sections(rows + other, null, emptySet())
            assertEquals(listOf("Needs You", "Recent"), first.map { it.title })
            assertEquals(listOf("cmux", "ghostty"), first.first().rows.map { it.id })
            assertEquals(rows.size + 1, first.sumOf { it.rows.size })
            val scoped = plan.sections(rows + other, "other", emptySet())
            assertEquals(listOf(other), scoped.flatMap { it.rows })
            assertTrue(plan.sections(emptyList(), null, emptySet()).isEmpty())
        }
    }

    @Test fun nativeGroupsCanBeFoldedAndUnfoldedWithoutDroppingLaterLooseRows() = runBlocking {
        val pinned = rows[2].copy(pinned = true)
        val grouped = rows[3].copy(group = "Build")
        val later = rows[4]
        val list = listOf(pinned, grouped, later)
        WorkspacePlan(demo = true).use { plan ->
            val original = plan.sections(list, null, emptySet())
            assertEquals(listOf(pinned), original.first { it.title == "Pinned" }.rows)
            val group = original.first { it.group == "Build" }
            assertEquals(listOf(grouped), group.rows)
            val folded = plan.sections(list, null, setOf(group.id))
            assertTrue(folded.single { it.id == group.id }.folded)
            assertEquals(listOf(pinned, later), folded.flatMap { it.rows })
            assertEquals(original, plan.sections(list, null, setOf("open/${group.id}")))
        }
    }

    private val one = WsItem("one", "Alpha", "mac", "Laptop", emptyList(), publicId = "ws_1", session = "S")
    private val two = one.copy(id = "two", name = "Beta", publicId = "ws_2")
    private val three = one.copy(id = "three", name = "Gamma", publicId = "ws_3")
    private val personal = mapOf("mac" to """
        {"workspaces":[{"session_id":"S","workspace_key":"one","index":0,"group":"ship"}],
         "groups":[{"id":"ship","name":"Old name","top_index":5,"collapsed":true}]}
    """.trimIndent().encodeToByteArray())

    private val sidebar = mapOf("mac" to """
        {"revision":"42","sections":[{"id":"sec_m_S","kind":{"type":"machine","session_id":"S"}}],
         "items":[
          {"id":"w3","section":"sec_m_S","order":"F","body":{"type":"workspace","ref":{"session_id":"S","workspace_id":"ws_3"}}},
          {"id":"itm_g_ship","section":"sec_m_S","order":"G","body":{"type":"group","name":"Ship","color":"blue"}},
          {"id":"w1","section":"sec_m_S","parent":"itm_g_ship","order":"H","body":{"type":"workspace","ref":{"session_id":"S","workspace_id":"ws_1"}}},
          {"id":"w2","section":"sec_m_S","order":"J","body":{"type":"workspace","ref":{"session_id":"S","workspace_id":"ws_2"}}},
          {"id":"itm_g_later","section":"sec_m_S","order":"K","body":{"type":"group","name":"Later"}},
          {"id":"itm_g_archive","section":"sec_m_S","order":"L","body":{"type":"group","name":"Archive","collapsed":true}}
         ]}
    """.trimIndent().encodeToByteArray())

    @Test fun sidebarDocumentWinsOverPersonalPlacesAndGroupMetadata() = runBlocking {
        WorkspacePlan().use { plan ->
            val result = plan.sections(listOf(one, two, three), null, emptySet(), sidebar, personal)
            assertEquals(listOf(three, one, two), result.flatMap { it.rows })
            assertEquals(listOf("", "Ship", "", "Later", "Archive"), result.map { it.title })
            val group = result.single { it.groupId == "ship" }
            assertEquals("blue", group.groupColor)
            assertEquals(listOf(one), group.rows)
            assertFalse(group.folded)
            assertTrue(result.last().folded)
        }
    }

    @Test fun firstFrameOnReconnectKeepsOnlyTheSameMacsArrangement() = runBlocking {
        WorkspacePlan().use { plan ->
            val first = plan.sections(listOf(one, two), null, emptySet(), personal = personal)
            assertTrue(first.single { it.groupId == "ship" }.folded)
            assertEquals(listOf(two), first.flatMap { it.rows })
            val reconnect = plan.sections(listOf(one, two, three), null, emptySet())
            assertTrue(reconnect.single { it.groupId == "ship" }.folded)
            assertEquals(listOf(two, three), reconnect.flatMap { it.rows })
            val other = one.copy(macId = "second")
            assertEquals(listOf(other), plan.sections(listOf(other), null, emptySet()).single().rows)
            val newSession = one.copy(session = "restarted")
            assertEquals(listOf(newSession), plan.sections(listOf(newSession), null, emptySet()).single().rows)
        }
    }

    @Test fun emptyGroupFoldsSurviveRefreshRelaunchAndFirstMember() = runBlocking {
        val saved = WorkspacePlan().use { plan ->
            val headers = plan.sections(emptyList(), null, emptySet(), sidebar)
            val later = headers.single { it.group == "Later" }
            val archive = headers.single { it.group == "Archive" }
            assertFalse(later.folded)
            assertTrue(archive.folded)
            val edited = emptySet<String>().withWorkspaceFold(later.id, true).withWorkspaceFold(archive.id, false)
            val refreshed = plan.sections(listOf(two), null, edited, sidebar)
            assertTrue(refreshed.single { it.id == later.id }.folded)
            assertFalse(refreshed.single { it.id == archive.id }.folded)
            assertEquals(0, refreshed.single { it.id == later.id }.members)
            edited
        }
        WorkspacePlan().use { plan ->
            val relaunched = plan.sections(emptyList(), null, saved, sidebar)
            assertTrue(relaunched.single { it.group == "Later" }.folded)
            assertFalse(relaunched.single { it.group == "Archive" }.folded)
            val next = sidebar.mapValues { (_, bytes) ->
                bytes.decodeToString().replace("42", "43")
                    .replace("\"parent\":\"itm_g_ship\"", "\"parent\":\"itm_g_later\"").encodeToByteArray()
            }
            val latest = plan.sections(listOf(one), null, saved, next)
            val later = latest.single { it.group == "Later" }
            assertTrue(later.folded)
            assertEquals(1, later.members)
            assertTrue(later.rows.isEmpty())
            val expanded = plan.sections(listOf(one), null, saved.withWorkspaceFold(later.id, false), next)
            assertEquals(listOf(one), expanded.single { it.id == later.id }.rows)
        }
    }
}
