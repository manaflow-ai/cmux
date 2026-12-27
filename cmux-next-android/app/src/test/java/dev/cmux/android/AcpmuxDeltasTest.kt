package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AcpmuxDeltasTest {
    private fun event(seq: Int, at: Int, text: String, ref: Int? = null): JSONObject {
        val result = JSONObject()
            .put("sessionId", "s1")
            .put("seq", seq)
            .put("at", at)
            .put("kind", "agent_message_chunk")
            .put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
                .put("content", JSONObject().put("text", text)))))
        if (ref != null) result.put("chunkRef", ref)
        return result
    }

    @Test fun compactChunksRebuildTheWholeEvent() {
        val deltas = AcpmuxDeltas()
        assertEquals("a", deltas.event(event(2, 100, "a", ref = 7)).optJSONObject("msg")
            ?.optJSONObject("params")?.optJSONObject("update")?.optJSONObject("content")?.optString("text"))
        val result = deltas.chunk(JSONObject().put("ref", 7).put("seq", 3).put("dt", 50).put("text", "b"))
        val rebuilt = (result as AcpmuxDeltas.ChunkResult.Event).params
        assertEquals("s1", result.sessionId)
        assertEquals(3, rebuilt.optInt("seq"))
        assertEquals(150, rebuilt.optInt("at"))
        assertEquals("b", rebuilt.optJSONObject("msg")?.optJSONObject("params")
            ?.optJSONObject("update")?.optJSONObject("content")?.optString("text"))
        assertEquals("a", deltas.event(event(4, 200, "a", ref = 9))
            .optJSONObject("msg")?.optJSONObject("params")?.optJSONObject("update")
            ?.optJSONObject("content")?.optString("text"))
        assertTrue(deltas.chunk(JSONObject().put("ref", 7).put("seq", 5).put("dt", 10).put("text", "c"))
            is AcpmuxDeltas.ChunkResult.UnknownRef)
    }

    @Test fun unknownChunkRefNeverGuessesAChat() {
        val deltas = AcpmuxDeltas()
        assertTrue(deltas.chunk(JSONObject().put("ref", 99).put("seq", 1).put("text", "x"))
            is AcpmuxDeltas.ChunkResult.UnknownRef)
    }

    @Test fun rowPatchesApplyMergeAndSpliceAndRejectWrongBase() {
        val deltas = AcpmuxDeltas()
        val whole = JSONObject().put("sessionId", "s1").put("rowSeq", 1)
            .put("session", JSONObject().put("preview", "one")
                .put("spans", JSONArray().put(JSONObject().put("ms", 10)).put(JSONObject().put("ms", 20))))
        deltas.changed(whole)
        val patch = JSONObject().put("sessionId", "s1").put("rowSeq", 2).put("baseRowSeq", 1)
            .put("patch", JSONObject().put("preview", "two").put("spans", JSONObject().put("\$splice",
                JSONArray().put(1).put(1).put(JSONArray().put(JSONObject().put("ms", 30))))))
        val changed = (deltas.patch(patch) as AcpmuxDeltas.RowResult.Changed).params
        assertEquals("two", changed.optJSONObject("session")?.optString("preview"))
        assertEquals(2, changed.optJSONObject("session")?.optJSONArray("spans")?.length())
        assertEquals(30, changed.optJSONObject("session")?.optJSONArray("spans")?.optJSONObject(1)?.optInt("ms"))
        assertNull(changed.opt("patch"))
        assertNull(changed.opt("baseRowSeq"))
        val gap = deltas.patch(JSONObject().put("sessionId", "s1").put("rowSeq", 4).put("baseRowSeq", 3)
            .put("patch", JSONObject().put("preview", "lost")))
        assertEquals(AcpmuxDeltas.RowResult.Gap("s1"), gap)
        assertNull(deltas.heldRow("s1"))
    }
}
