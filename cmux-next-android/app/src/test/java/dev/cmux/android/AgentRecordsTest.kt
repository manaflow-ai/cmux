package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentRecordsTest {
    private fun AgentRecords.mux(kind: String, msg: String) =
        append(JSONObject().put("dir", "mux").put("kind", kind).put("msg", JSONObject(msg)))

    private fun AgentRecords.update(body: String) =
        append(JSONObject().put("dir", "in").put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject(body)))))

    @Test
    fun streamHonorsWhitespaceAndReplacements() {
        val records = AgentRecords()
        records.mux("user_message", """{"turnId":"a","promptId":"client","text":"Hi!"}""")
        records.mux("turn_started", """{"turnId":"a"}""")
        val first = records.rows
        assertEquals("client", first.single().promptId)
        assertTrue(records.busy)
        for (chunk in listOf("Hello", " ", "world")) {
            records.update("""{"sessionUpdate":"agent_message_chunk","messageId":"one","content":{"type":"text","text":"$chunk"}}""")
        }
        assertEquals("Hello world", records.rows.last().text)
        assertEquals("a", records.rows.last().turnId)
        assertEquals(1, first.size)
        records.mux("message_superseded", """{"oldMessageId":"one"}""")
        assertEquals(first, records.rows)
        records.mux("turn_result", """{"turnId":"other","status":"completed"}""")
        assertTrue(records.busy)
        records.mux("turn_result", """{"turnId":"a","status":"failed"}""")
        assertFalse(records.busy)
        assertEquals(AgentRowKind.FAILED, records.rows.last().kind)
    }

    @Test
    fun toolDeltasOnlyUpdateKnownRows() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"hidden","_meta":{"acpmux":{"planTool":true}}}""")
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"hidden","title":"Not shown"}""")
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"t","title":"Read","content":[{"type":"content","content":{"type":"text","text":"first"}}]}""")
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"t","_meta":{"terminal_output":{"data":" part"}}}""")
        // The displayed content takes precedence over pi terminal data.
        assertEquals("first", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"t","content":[]}""")
        assertEquals(" part", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"t","status":"completed","content":[{"type":"text","text":"new"}]}""")
        assertEquals("Read", records.rows.single().text)
        assertEquals("new", records.rows.single().detail)
        assertEquals("completed", records.rows.single().resolved)
    }

    @Test
    fun permissionChangesInvalidateTheOriginalCard() {
        val original = JSONObject("""{"toolCall":{"title":"Inspect project","rawInput":{"command":"pwd"}},"options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"no"}]}""")
        val ask = agentPermissionRow("p", original)
        assertEquals("yes", ask.allowOptionId)
        assertEquals("no", ask.rejectOptionId)
        assertEquals("pwd", ask.detail)
        val reordered = JSONObject().put("options", original.get("options")).put("toolCall", original.get("toolCall"))
        assertEquals(ask, agentPermissionRow("p", reordered))
        original.getJSONObject("toolCall").put("toolCallId", "new")
        assertNotEquals(ask.permissionFingerprint, agentPermissionRow("p", original).permissionFingerprint)
        assertNull(agentPermissionRow("p", JSONObject()).permissionId)
        val records = AgentRecords()
        records.mux("permission_request", """{"permissionId":"p","request":$original}""")
        assertTrue(records.busy)
        records.mux("permission_decision", """{"permissionId":"p","outcome":{"outcome":"selected","optionId":"no"}}""")
        records.mux("permission_request", """{"permissionId":"p","request":$original}""")
        assertEquals("Denied", records.rows.single().resolved)
        assertFalse(records.busy)
    }

    @Test
    fun normalizedQuestionsWinAndClaudePreservesPromptText() {
        val claude = JSONObject("""{"toolCall":{"rawInput":{"questions":[{"question":"Which? ","options":[{"label":"A"},{"label":"A"}]}]}}}""")
        val row = agentPermissionRow("id", claude)
        assertEquals("claude", row.questionHarness)
        assertEquals("Which? ", row.questions.single().prompt)
        assertEquals(listOf("A", "A#2"), row.questions.single().choices.map { it.id })
        claude.getJSONObject("toolCall").put("_meta", JSONObject("""{"acpmux":{"question":{"harness":"codex","items":[{"id":"key","prompt":"Enter text","options":[],"allowsOther":true}]}}}"""))
        val normalized = agentPermissionRow("id", claude)
        assertEquals("codex", normalized.questionHarness)
        assertEquals("key", normalized.questions.single().id)
        assertTrue(normalized.questions.single().allowsOther)
    }

    @Test
    fun onlyLocalAbsoluteAttachmentsAreProjected() {
        val records = AgentRecords()
        records.mux("user_message", """{"turnId":"a","text":"file","inlineParts":[
          {"kind":"file","uri":"file:///tmp/my%20photo.png"},
          {"kind":"file","uri":"file://example.com/tmp/info.txt"},
          {"kind":"file","uri":"https://example.com/file"},
          {"kind":"file","uri":"file:relative"},
          {"kind":"file","uri":"file:///tmp/no%00.txt"}
        ]}""")
        assertEquals(listOf("/tmp/my photo.png"), records.rows.single().attachmentPaths)
        assertEquals(listOf("my photo.png"), records.rows.single().attachments)
    }

    @Test
    fun unknownRecordsAndHiddenThoughtChunksDoNotBecomeVisible() {
        val records = AgentRecords()
        records.append(JSONObject())
        records.update("""{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Internal"}}""")
        records.mux("host_notice", """{"source":"resume","text":"hidden"}""")
        records.mux("unknown", "{}")
        assertTrue(records.rows.isEmpty())
        records.setStatus("waiting")
        assertTrue(records.busy)
        records.setStatus("idle")
        assertFalse(records.busy)
        records.mux("host_notice", """{"text":"Reconnected"}""")
        assertEquals("Reconnected", records.rows.single().text)
    }

    @Test
    fun slashCommandsNormalizeNamesAndOnlyNamedClaudeCommandsWaitForTheirOwnTurn() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"available_commands_update","availableCommands":[
            {"name":"/compact","description":"Shorten history"},{"name":"loop"},{"name":"invalid name"}
        ]}""")
        assertEquals(setOf("compact", "loop"), records.commands.keys)
        assertTrue(agentQueuesCommand("  /LOOP review ", "claude-cr", records.commands.keys))
        assertTrue(agentQueuesCommand("/compact", "cmux", records.commands.keys))
        assertFalse(agentQueuesCommand("/loop", "codex", records.commands.keys))
        assertFalse(agentQueuesCommand("/tmp/readme", "claude", records.commands.keys))
    }

    @Test
    fun changesShowTheReplacementAndKeepThreeContextLines() {
        val old = "a\nb\nc\nd\nold\ne\nf\ng\nh\n"
        val new = old.replace("old", "new\nnext")
        val row = requireNotNull(agentPatch("key", "test.kt", old, new))
        assertEquals(2, row.inserted)
        assertEquals(1, row.removed)
        assertEquals(" b\n c\n d\n-old\n+new\n+next\n e\n f\n g", row.detail)
        assertNull(agentPatch("key", "test.kt", old, old))
    }

    @Test
    fun durationComesFromThisTurnsTimestamps() {
        val records = AgentRecords()
        records.append(JSONObject("""{"dir":"mux","at":100,"kind":"turn_started","msg":{"turnId":"a"}}"""))
        records.update("""{"sessionUpdate":"agent_message_chunk","content":{"text":"done"}}""")
        records.append(JSONObject("""{"dir":"mux","at":1150,"kind":"turn_result","msg":{"turnId":"a"}}"""))
        assertEquals("1.1s", records.rows.single().duration)
    }

    @Test
    fun formattedOutputAndTerminalChunksNeverRepeatTheCommand() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"run","title":"Execute","rawInput":{"command":["sh","-lc","cat missing"]}}""")
        assertEquals("cat missing", records.rows.single().toolCommand)
        assertEquals("", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","_meta":{"terminal_output":{"data":"first"}}}""")
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","_meta":{"terminal_output":{"data":"\n "}}}""")
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","terminalOutput":"second"}""")
        assertEquals("first\n second", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","rawOutput":{"formatted_output":"No such file or directory","exit_code":2}}""")
        assertEquals("No such file or directory", records.rows.single().detail)
        assertEquals("failed", records.rows.single().resolved)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","status":"completed"}""")
        assertEquals("failed", records.rows.single().resolved)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","content":[{"type":"text","text":"Authoritative"}]}""")
        assertEquals("Authoritative", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","content":[]}""")
        assertEquals("No such file or directory", records.rows.single().detail)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"run","rawOutput":{}}""")
        assertEquals("first\n second", records.rows.single().detail)
    }

    @Test
    fun contentReplacementsRemoveObsoleteDiffRows() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"edit","content":[
            {"type":"diff","path":"A.kt","oldText":"a","newText":"b"}
        ]}""")
        assertEquals(AgentRowKind.EDIT, records.rows.last().kind)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"edit","status":"completed"}""")
        assertEquals("A.kt", records.rows.last().text)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"edit","content":[]}""")
        assertEquals(AgentRowKind.TOOL, records.rows.single().kind)
    }

    @Test
    fun toolImagesAreBoundedDeduplicatedAndReplacedWithContent() {
        val records = AgentRecords()
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"read","content":[
            {"type":"image","mimeType":"image/png","data":"ZGF0YQ=="},
            {"type":"content","content":{"type":"image","mimeType":"image/jpeg","data":"ZGF0YQ=="}},
            {"type":"image","mimeType":"image/png","data":""},
            {"type":"image","mimeType":"image/svg+xml","data":"bad"},
            {"type":"content","content":{"type":"image","mimeType":"image/jpeg","data":"Yg=="}},
            {"type":"image","mimeType":"image/webp","data":"Yw=="},
            {"type":"image","mimeType":"image/gif","data":"ZA=="},
            {"type":"image","mimeType":"image/png","data":"ZQ=="},
            {"type":"text","text":"Caption"}
        ]}""")
        val first = records.rows.single()
        assertEquals(listOf("image/png", "image/jpeg", "image/webp", "image/gif"), first.toolImages.map { it.mimeType })
        assertEquals("Caption", first.detail)
        assertFalse(first.toString().contains("ZGF0YQ=="))
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"read","status":"completed"}""")
        assertEquals(first.toolImages, records.rows.single().toolImages)
        records.update("""{"sessionUpdate":"tool_call_update","toolCallId":"read","content":[]}""")
        assertTrue(records.rows.single().toolImages.isEmpty())
        assertEquals("", records.rows.single().detail)
        assertEquals(4, first.toolImages.size)
    }

    private fun background(notice: String, description: String = "Build"): AgentRecords {
        val records = AgentRecords()
        records.mux("user_message", """{"turnId":"t","promptId":"bg-done-bg-1","text":"[notice from acpmux] hidden",
            "_meta":{"provenance":{"kind":"notice","bgTaskDescription":"$description","bgTaskId":"bg-1","notice":$notice}}}""")
        assertEquals(AgentRowKind.NOTICE, records.rows.single().kind)
        assertFalse(records.rows.single().text.contains("[notice from acpmux]"))
        records.mux("turn_started", """{"turnId":"t"}""")
        return records
    }

    private fun AgentRecords.reply(words: String) {
        val content = JSONObject().put("type", "text").put("text", words)
        update("""{"sessionUpdate":"agent_message_chunk","messageId":"a","content":$content}""")
    }

    @Test
    fun backgroundTaskLinesDistinguishMaskedExitFailureAndAcknowledgement() {
        for (notice in listOf(
            """{"severity":"warn","title":"Build (exit 0; this exit may not be its own)"}""",
            """{"severity":"warn","outcome":"unverified"}""",
        )) {
            val records = background(notice)
            assertEquals("Background task finished, exit not verified: Build", records.rows.single().text)
            records.reply("Noted.")
            assertEquals("Noted.", records.rows.single().detail)
            records.mux("turn_result", """{"turnId":"t","status":"completed"}""")
            assertEquals("Noted.", records.rows.single().childRows.single().text)
            assertFalse(records.busy)
        }
        val failed = background("""{"title":"Build (exit -2)"}""")
        failed.reply("Noted.")
        assertEquals("Background task failed: Build · Exit -2", failed.rows.single().text)
        failed.mux("turn_result", """{"turnId":"t","status":"completed"}""")
        assertEquals(listOf(AgentRowKind.NOTICE, AgentRowKind.RESPONSE), failed.rows.map { it.kind })
        assertEquals("Noted.", failed.rows.last().text)
        val stopped = background("""{"severity":"warn","title":"Stopped"}""", description = "")
        assertEquals("Background task failed: bg-1", stopped.rows.single().text)
    }

    @Test
    fun onlyQuietSuccessfulBackgroundRepliesFoldAndSteeringReleasesTheTurn() {
        for (words in listOf("Summary\nSecond line", "Try again?", "https://example.com", "🐈".repeat(161))) {
            val records = background("""{"outcome":"finished"}""")
            records.reply(words)
            assertEquals(1, records.rows.size)
            records.mux("turn_result", """{"turnId":"t","status":"completed"}""")
            assertEquals(words, records.rows[1].text)
        }
        val quiet = background("""{"outcome":"finished"}""")
        quiet.reply("🐈".repeat(160))
        quiet.mux("turn_result", """{"turnId":"t","status":"completed"}""")
        assertEquals(1, quiet.rows.size)
        val records = background("""{"outcome":"finished"}""")
        records.reply("Noted.")
        records.mux("user_message", """{"turnId":"t","promptId":"person","text":"Also lint.","steer":true}""")
        records.mux("turn_result", """{"turnId":"t","status":"completed"}""")
        assertEquals(listOf("Background task finished: Build", "Noted.", "Also lint."), records.rows.map { it.text })
    }

    @Test
    fun incomingMessagesNeedProvenanceAndAnExactEnvelope() {
        val records = AgentRecords()
        records.mux("user_message", """{"turnId":"t1","promptId":"bg-done-1","text":"[notice from acpmux] Typed by me"}""")
        assertNull(records.rows.single().sender)
        assertEquals(AgentRowKind.PROMPT, records.rows.single().kind)
        val body = """[cmux agent message]\nMessage id: m1\n---\nReply\n--- end of message m1 ---"""
        val meta = """{"provenance":{"kind":"agent_message","from":"acp:s1","fromName":"Reviewer","msgId":"m1"}}"""
        records.mux("user_message", """{"turnId":"t2","text":"$body","_meta":$meta}""")
        assertEquals("Reviewer", records.rows.last().sender)
        assertEquals("Reply", records.rows.last().text)
        records.mux("user_message", """{"turnId":"t3","text":"$body more","_meta":$meta}""")
        assertTrue(records.rows.last().text.endsWith("more"))
        records.mux("user_message", """{"turnId":"t4","text":"Hello","_meta":{"provenance":{"kind":"unverified","fromName":"Claim"}}}""")
        assertEquals("Unverified sender", records.rows.last().sender)
        records.mux("user_message", """{"turnId":"t5","text":"[agent message 1 of 2] from Alpha\nOne\n[agent message 2 of 2] from Beta\nTwo","_meta":{"provenance":{"kind":"agent_digest"}}}""")
        assertEquals("Alpha, Beta", records.rows.last().sender)
        assertEquals("Alpha: One\n\nBeta: Two", records.rows.last().text)
    }

    private fun AgentRecords.child(meta: String, update: String = "{}") =
        append(JSONObject("""{"dir":"in","msg":{"params":{"_meta":{"acpmux":$meta},"update":$update}}}"""))

    @Test
    fun subagentChangesRouteNestedToolsAndNeverLeakIntoTheParent() {
        val records = AgentRecords()
        records.mux("turn_started", """{"turnId":"parent"}""")
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"spawn","title":"Spawn"}""")
        records.child("""{"subagents":[{"id":"a","name":"Review","task":"Check transport","toolCallId":"spawn"}]}""")
        records.child("""{"subagent":"a"}""", """{"sessionUpdate":"agent_message_chunk","content":{"text":"I found"}}""")
        records.child("""{"subagent":"a"}""", """{"sessionUpdate":"agent_message_chunk","content":{"text":" two."}}""")
        records.child("""{"subagent":"a"}""", """{"sessionUpdate":"agent_thought_chunk","content":{"text":"hidden"}}""")
        records.child("""{"subagents":[{"id":"b","parent":"a","name":"Test","prompt":"Try both"}],"subagent":"b"}""",
            """{"sessionUpdate":"tool_call","toolCallId":"same","title":"Run"}""")
        records.child("""{"subagent":"b"}""", """{"sessionUpdate":"tool_call_update","toolCallId":"same","rawOutput":{"formatted_output":"Passed"}}""")
        records.child("""{"subagents":[{"id":"b","state":"completed"},{"id":"a","state":"disconnected"}]}""")
        val review = records.rows.single()
        assertEquals("Review", review.text)
        assertEquals("Check transport", review.detail)
        assertEquals("disconnected", review.resolved)
        assertEquals(listOf("I found two.", "Test"), review.childRows.map { it.text })
        val nested = review.childRows.last()
        assertEquals("completed", nested.resolved)
        assertEquals("Passed", nested.childRows.single().detail)
        records.child("""{"subagent":"missing"}""", """{"sessionUpdate":"agent_message_chunk","content":{"text":"hidden"}}""")
        records.child("""{"subagents":[{"id":"a","state":"running","name":"Review again"}]}""")
        records.update("""{"sessionUpdate":"tool_call","toolCallId":"same","title":"Parent's own tool"}""")
        assertEquals(listOf("Review again", "Parent's own tool"), records.rows.map { it.text })
        assertEquals("running", records.rows.first().resolved)
        assertFalse(records.rows.toString().contains("hidden"))
        assertEquals("disconnected", review.resolved)
    }
}
