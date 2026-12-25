package dev.cmux.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentFullOutputTest {
    private fun cutRow(seq: Long = 3, bytes: Long = 2_400_000, id: String = "t") = AgentRow(
        "tool:$id", AgentRowKind.TOOL, "Run tool", detail = "head", toolCallId = id,
        outputCut = AgentToolOutputCut(bytes, seq),
    )
    private fun full(seq: Long = 3, id: String = "t", text: String = "whole output") = JSONObject()
        .put("sessionId", "chat").put("seq", seq).put("dir", "in")
        .put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
            .put("sessionUpdate", "tool_call_update").put("toolCallId", id).put("status", "completed")
            .put("content", org.json.JSONArray().put(JSONObject().put("type", "content")
                .put("content", JSONObject().put("type", "text").put("text", text)))))))

    @Test fun acceptsOnlyTheExactSessionSeqAndToolIdentity() = runBlocking {
        val calls = mutableListOf<JSONObject>()
        val reader = AgentFullOutputReader("chat", "mac", { true }) { _, params, target ->
            assertEquals("mac", target)
            calls += params
            JSONObject().put("events", org.json.JSONArray().put(full()))
        }
        val result = reader.read(cutRow())
        assertEquals("whole output", result?.detail)
        assertEquals(1, calls.size)
        assertEquals("chat", calls.single().getString("sessionId"))
        assertEquals(2L, calls.single().getLong("afterSeq"))
        assertEquals(1, calls.single().getInt("limit"))
        assertNull(reader.read(cutRow(id = "other")))
        assertNull(reader.read(cutRow(seq = 0)))
        assertNull(reader.read(cutRow(bytes = 31L * 1024 * 1024 + 1)))
    }

    @Test fun coalescesConcurrentReadsAndRetriesAfterMalformedReply() = runBlocking {
        var count = 0
        val gate = CompletableDeferred<Unit>()
        val reader = AgentFullOutputReader("chat", "mac", { true }) { _, _, _ ->
            count++
            if (count == 1) { gate.await(); JSONObject() } else JSONObject().put("events", org.json.JSONArray().put(full()))
        }
        val row = cutRow()
        val a = async { reader.read(row) }
        val b = async { reader.read(row) }
        delay(20)
        gate.complete(Unit)
        assertNull(a.await())
        assertNull(b.await())
        assertEquals("whole output", reader.read(row)?.detail)
        assertEquals(2, count)
    }

    @Test fun cancellationDoesNotPublishAndAClosedReaderCanRetry() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val finished = AtomicBoolean(false)
        val reader = AgentFullOutputReader("chat", "mac", { true }) { _, _, _ ->
            try { started.complete(Unit); awaitCancellation() } finally { finished.set(true) }
        }
        val job = launch { reader.read(cutRow()) }
        withTimeout(5_000) { started.await() }
        job.cancelAndJoin()
        assertTrue(finished.get())
    }

    @Test fun refusedReadKeepsThePreviewAndRetryPreservesRowIdentity() = runBlocking {
        var first = true
        val row = cutRow().copy(id = "original", turnId = "turn", detail = "partial output")
        val reader = AgentFullOutputReader("chat", "mac", { true }) { _, _, _ ->
            if (first) {
                first = false
                throw java.io.IOException("Read refused")
            }
            JSONObject().put("events", org.json.JSONArray().put(full()))
        }
        assertNull(reader.read(row))
        assertEquals("partial output", row.detail)
        val result = requireNotNull(reader.read(row))
        assertEquals("original", result.id)
        assertEquals("turn", result.turnId)
        assertEquals("whole output", result.detail)
        assertNull(result.outputCut)
    }

    @Test fun markerProjectionClearsWhenWholeContentArrives() {
        val records = AgentRecords()
        records.append(JSONObject().put("dir", "in").put("seq", 1).put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
            .put("sessionUpdate", "tool_call").put("toolCallId", "t").put("title", "Run tool")))))
        records.append(JSONObject().put("dir", "in").put("seq", 3).put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
            .put("sessionUpdate", "tool_call_update").put("toolCallId", "t").put("content", org.json.JSONArray().put(JSONObject().put("type", "content").put("content", JSONObject().put("type", "text").put("text", "head"))))
            .put("_meta", JSONObject().put("acpmux", JSONObject().put("cut", JSONObject().put("bytes", 2400000).put("seq", 3))))))))
        assertEquals(3L, records.rows.single().outputCut?.seq)
        records.append(full())
        assertNull(records.rows.single().outputCut)
        assertEquals("whole output", records.rows.single().detail)
    }
}
