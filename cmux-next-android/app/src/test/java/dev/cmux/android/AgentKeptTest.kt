package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentKeptTest {
    private val key = AgentHistoryKey("mac-a", "session-1", "/workspace")

    @Test fun archiveRoundTripKeepsPresentationRowsAndDropsActions() {
        val rows = listOf(
            AgentRow("p", AgentRowKind.PROMPT, "read README", attachments = listOf("/private/readme.md")),
            AgentRow("a", AgentRowKind.RESPONSE, "# Done", duration = "1.2s", sender = "Codex"),
            AgentRow("q", AgentRowKind.QUESTION, "Choose", questions = AgentExamples.questions),
            AgentRow("edit", AgentRowKind.EDIT, "main.kt", "+ line", inserted = 1),
        )
        val restored = AgentKeptCodec.decode(AgentKeptCodec.encode(AgentKeptSnapshot(key, rows, true, 42L)), key)
        assertNotNull(restored)
        assertEquals(listOf(AgentRowKind.PROMPT, AgentRowKind.RESPONSE, AgentRowKind.EDIT), restored!!.rows.map { it.kind })
        assertEquals("readme.md", restored.rows.first().attachments.single())
        assertTrue(restored.rows.all { it.id.startsWith("kept:") })
        assertTrue(restored.hasEarlier)
    }

    @Test fun archiveIsBoundToMacSessionAndWorkspace() {
        val payload = AgentKeptCodec.encode(AgentKeptSnapshot(key, listOf(AgentRow("x", AgentRowKind.NOTICE, "saved")), false, 9L))
        assertNull(AgentKeptCodec.decode(payload, key.copy(macId = "other")))
        assertNull(AgentKeptCodec.decode(payload, key.copy(sessionId = "other")))
        assertNull(AgentKeptCodec.decode(payload, key.copy(workspace = null)))
        assertNotNull(AgentKeptCodec.decode(payload, key))
    }

    @Test fun archiveNeverCarriesQuestionPermissionOrApprovalFields() {
        val permission = AgentRow("permission", AgentRowKind.PERMISSION, "Run", permissionId = "secret-permission", allowOptionId = "allow", rejectOptionId = "reject", permissionFingerprint = "fingerprint")
        val payload = AgentKeptCodec.encode(AgentKeptSnapshot(key, listOf(permission), false, 0L))
        assertEquals(0, payload.getJSONArray("rows").length())
        assertFalse(payload.toString().contains("secret-permission"))
        assertFalse(payload.toString().contains("fingerprint"))
    }

    @Test fun oversizedHistoryKeepsNewestRowsWithinBound() {
        val rows = (0..400).map { AgentRow("row-$it", AgentRowKind.RESPONSE, "x".repeat(2_000)) }
        val payload = AgentKeptCodec.encode(AgentKeptSnapshot(key, rows, false, 1L))
        assertTrue(payload.toString().toByteArray().size <= 512 * 1024)
        val restored = AgentKeptCodec.decode(payload, key)!!
        assertTrue(restored.rows.size <= 80)
        assertTrue(restored.rows.last().id.endsWith("400"))
    }

    @Test fun firstFrameShowsCachedRowsWhileAttachIsSlowAndNeverClaimsOfflineWithCache() {
        val cached = AgentKeptSnapshot(key, listOf(AgentRow("x", AgentRowKind.RESPONSE, "cached")), true, 2L)
        val frame = AgentKeptCodec.firstFrame(cached, online = true, loading = true)
        assertEquals(listOf("cached"), frame.rows.map { it.text })
        assertFalse(frame.offline)
        assertFalse(frame.loading)
        assertTrue(frame.fromCache)
        val empty = AgentKeptCodec.firstFrame(null, online = false, loading = true)
        assertTrue(empty.offline)
        assertTrue(empty.loading)
    }

    @Test fun archiveRejectsMalformedAndTooManyRows() {
        val malformed = JSONObject().put("version", 1).put("archiveId", key.archiveId()).put("macId", key.macId).put("sessionId", key.sessionId).put("workspace", key.workspace).put("capturedAt", 1L).put("rows", "not-an-array")
        assertNull(AgentKeptCodec.decode(malformed, key))
        val tooMany = AgentKeptCodec.encode(AgentKeptSnapshot(key, (0..80).map { AgentRow("$it", AgentRowKind.NOTICE, "x") }, false, 1L))
        assertTrue(tooMany.getJSONArray("rows").length() <= 80)
    }
}
