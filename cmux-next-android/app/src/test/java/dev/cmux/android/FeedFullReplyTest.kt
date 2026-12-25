package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class FeedFullReplyTest {
    private fun page(hasMore: Boolean, vararg records: String): JSONObject = JSONObject()
        .put("hasMore", hasMore)
        .put("events", org.json.JSONArray().apply { records.forEach { put(JSONObject(it)) } })

    @Test fun joinsChunksUntilRequestedTurn() {
        val result = feedFullReply(page(false,
            """{"sessionId":"s","seq":1,"kind":"user_message","msg":{"turnId":"t"}}""",
            """{"sessionId":"s","seq":2,"kind":"agent_message_chunk","msg":{"params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m","content":{"type":"text","text":"hello "}}}}}""",
            """{"sessionId":"s","seq":3,"kind":"agent_message_chunk","msg":{"params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m","content":{"type":"text","text":"world"}}}}}""",
            """{"sessionId":"s","seq":4,"kind":"turn_result","msg":{"turnId":"t","status":"completed"}}""",
            """{"sessionId":"s","seq":5,"kind":"agent_message_chunk","msg":{"params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"later","content":{"type":"text","text":"later"}}}}}""",
        ), "s", "t")
        assertEquals("hello world", result)
    }

    @Test fun acceptsSessionUpdateFixtureShape() {
        val result = feedFullReply(page(false,
            """{"sessionId":"s","seq":1,"kind":"user_message","msg":{"turnId":"t"}}""",
            """{"sessionId":"s","seq":2,"kind":"session/update","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"from "}}}}}""",
            """{"sessionId":"s","seq":3,"kind":"session/update","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"fixture"}}}}}""",
            """{"sessionId":"s","seq":4,"kind":"turn_result","msg":{"turnId":"t"}}""",
        ), "s", "t")
        assertEquals("from fixture", result)
    }

    @Test fun initialChunkNeedsCompletePageOrBoundary() {
        val record = """{"sessionId":"s","seq":2,"kind":"agent_message_chunk","msg":{"params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"reply"}}}}}"""
        val end = """{"sessionId":"s","seq":3,"kind":"turn_result","msg":{"turnId":"t"}}"""
        assertNull(feedFullReply(page(true, record, end), "s", "t"))
        assertEquals("reply", feedFullReply(page(false, record, end), "s", "t"))
    }

    @Test fun toolBoundaryMakesPartialPageKnown() {
        val result = feedFullReply(page(true,
            """{"sessionId":"s","seq":4,"kind":"tool_call","msg":{}}""",
            """{"sessionId":"s","seq":5,"kind":"agent_message_chunk","msg":{"params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m","content":{"type":"text","text":"reply"}}}}}""",
            """{"sessionId":"s","seq":6,"kind":"turn_result","msg":{"turnId":"t"}}""",
        ), "s", "t")
        assertEquals("reply", result)
    }

    @Test fun ignoresOtherSessionsAndWrongTurn() {
        val page = page(false,
            """{"sessionId":"other","seq":1,"kind":"agent_message_chunk","msg":{"content":{"type":"text","text":"bad"}}}""",
            """{"sessionId":"s","seq":2,"kind":"agent_message_chunk","msg":{"content":{"type":"text","text":"right"}}}""",
            """{"sessionId":"s","seq":3,"kind":"turn_result","msg":{"turnId":"other"}}""",
        )
        assertNull(feedFullReply(page, "s", "t"))
    }

    @Test fun latestMessageAfterToolBoundaryWins() {
        val result = feedFullReply(page(false,
            """{"sessionId":"s","seq":1,"kind":"user_message","msg":{"turnId":"t"}}""",
            """{"sessionId":"s","seq":2,"kind":"agent_message_chunk","msg":{"content":{"type":"text","text":"first"},"messageId":"a"}}""",
            """{"sessionId":"s","seq":3,"kind":"tool_call","msg":{}}""",
            """{"sessionId":"s","seq":4,"kind":"agent_message_chunk","msg":{"content":{"type":"text","text":"second"},"messageId":"b"}}""",
            """{"sessionId":"s","seq":5,"kind":"turn_result","msg":{"turnId":"t"}}""",
        ), "s", "t")
        assertEquals("second", result)
    }

    @Test fun capsLongReplyAndTrimsWhitespace() {
        val long = "x".repeat(16_100)
        val escaped = JSONObject.quote(long)
        val record = "{" + "\"sessionId\":\"s\",\"seq\":1,\"kind\":\"agent_message_chunk\",\"msg\":{" +
            "\"content\":{" + "\"type\":\"text\",\"text\":" + escaped + "}}}"
        val end = """{"sessionId":"s","seq":2,"kind":"turn_result","msg":{"turnId":"t"}}"""
        val result = feedFullReply(page(false, record, end), "s", "t")!!
        assertEquals(16_001, result.length)
        assertEquals('…', result.last())
    }
}
