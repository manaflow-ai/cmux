package dev.cmux.android

import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChiefEditPermissionsTest {
    private val now = 1_700_000_000_000L
    private fun own(age: Long = 30_000L, seq: Long? = 7L, count: Int = 0) =
        ChiefBubble("m", "hello", mine = true, seq = seq,
            createdAtMs = now - age, editCount = count)

    @Test fun editMatchesIosSenderPlainTextWindowAndLimit() {
        assertTrue(chiefCanEdit(own(), now))
        assertTrue(chiefCanEdit(own(age = chiefEditWindowMs - 1), now))
        assertFalse(chiefCanEdit(own(age = chiefEditWindowMs), now))
        assertFalse(chiefCanEdit(own(age = chiefEditWindowMs + 1), now))
        assertFalse(chiefCanEdit(own(age = -1), now))
        assertFalse(chiefCanEdit(own(count = chiefMaxEdits), now))
    }

    @Test fun editRejectsNonTextAndNonOwnedRows() {
        assertFalse(chiefCanEdit(own().copy(mine = false), now))
        assertFalse(chiefCanEdit(own().copy(seq = null), now))
        assertFalse(chiefCanEdit(own().copy(retracted = true), now))
        assertFalse(chiefCanEdit(own().copy(attachment = "att"), now))
        assertFalse(chiefCanEdit(own().copy(files = listOf(JSONObject())), now))
        assertFalse(chiefCanEdit(own().copy(hasPoll = true), now))
        assertFalse(chiefCanEdit(own().copy(isNotice = true), now))
    }

    @Test fun missingAttachmentHashDoesNotMakeTheMessageEditable() {
        val wire = JSONObject().apply {
            put("id", "m")
            put("seq", 7)
            put("author", "user_local")
            put("created_at", Instant.ofEpochMilli(now - 30_000L).toString())
            put("parts", JSONArray().put(JSONObject().put("type", "text").put("text", "draft")))
        }
        assertTrue(chiefCanEdit(requireNotNull(chiefBubble(wire)), now))
        wire.getJSONArray("parts").put(JSONObject().put("type", "attachment"))
        val projected = requireNotNull(chiefBubble(wire))
        assertTrue(projected.files.isEmpty())
        assertTrue(projected.hasAttachment)
        assertFalse(chiefCanEdit(projected, now))
    }

    @Test fun undoSendHasItsOwnTwoMinuteWindow() {
        assertTrue(chiefCanUnsend(own(age = chiefUndoSendWindowMs - 1), now))
        assertFalse(chiefCanUnsend(own(age = chiefUndoSendWindowMs), now))
        assertFalse(chiefCanUnsend(own(age = chiefUndoSendWindowMs + 1), now))
        assertFalse(chiefCanUnsend(own().copy(mine = false), now))
        assertFalse(chiefCanUnsend(own().copy(retracted = true), now))
        assertFalse(chiefCanUnsend(own().copy(isNotice = true), now))
        assertFalse(chiefCanUnsend(own(seq = null), now))
    }

    @Test fun wireProjectionCarriesMutationMetadata() {
        val created = Instant.ofEpochMilli(now - 30_000L).toString()
        val edited = Instant.ofEpochMilli(now - 1_000L).toString()
        val row = JSONObject().apply {
            put("id", "m")
            put("seq", 7)
            put("author", "user_local")
            put("created_at", created)
            put("edited_at", edited)
            put("edit_count", 2)
            put("notice", true)
            put("parts", JSONArray().put(JSONObject().put("type", "poll")))
        }
        val projected = requireNotNull(chiefBubble(row))
        assertTrue(projected.mine)
        assertTrue(projected.hasPoll)
        assertTrue(projected.isNotice)
        assertTrue(projected.createdAtMs == now - 30_000L)
        assertTrue(projected.editedAtMs == now - 1_000L)
        assertTrue(projected.editCount == 2)
        assertFalse(chiefCanEdit(projected, now))
        assertFalse(chiefCanUnsend(projected, now))
    }
}
