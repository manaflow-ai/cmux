package dev.cmux.android

import java.io.IOException
import java.security.MessageDigest
import java.util.Base64
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentPromptImagesTest {
    private val fixture = requireNotNull(AgentExamples.rows("agent-incoming").last().promptImage)
    private val bytes = Base64.getDecoder().decode(fixture.data)
    private val id = PairProof.hex(MessageDigest.getInstance("SHA-256").digest(bytes))
    private val image = AgentRecordedImage(0, id, "Photo")
    private val row = AgentRow("prompt:one", AgentRowKind.PROMPT, "Look", recordedImages = listOf(image))
    private fun reply() = JSONObject().put("mimeType", "image/png").put("data", fixture.data)
    private suspend fun AgentPromptImages.readSize(target: AgentRow = row, photo: AgentRecordedImage = image) =
        read(target, photo) { data, mime ->
            assertEquals("image/png", mime)
            assertArrayEquals(bytes, data)
            data.size
        }

    @Test fun projectOnlyRecordedDigestsKeepDuplicateTilesAndSeparateRealFiles() {
        fun entry(digest: String = id, name: String? = null) = JSONObject().put("id", digest).put("name", name)
        val images = JSONArray().put(entry()).put(entry(name = "clip.MOV frame at 0:01.0"))
            .put(entry(name = "/private/second.png")).put(entry("acpmux-image:$id"))
            .put(entry(id.uppercase())).put(entry("../anything")).put(entry("")).put(entry(id.drop(1)))
            .put(JSONObject().put("data", fixture.data).put("name", "no-id.jpg"))
        val msg = JSONObject().put("turnId", "one").put("images", images)
            .put("inlineParts", JSONArray().put(JSONObject().put("kind", "file").put("uri", "file:///work/doc.md")))
        val event = JSONObject().put("sessionId", "chat").put("seq", 1)
            .put("dir", "mux").put("kind", "user_message").put("msg", msg)
        val history = AgentHistory("chat", AgentPage(emptyList(), null))
        assertFalse(history.append(JSONObject(event.toString()).put("sessionId", "different")))
        assertTrue(history.append(event))
        val prompt = history.rows().single()
        assertEquals(listOf(image, image.copy(index = 2, name = "second.png")), prompt.recordedImages)
        assertEquals(listOf("doc.md"), prompt.attachments)
        assertEquals(listOf("/work/doc.md"), prompt.attachmentPaths)
        val key = AgentHistoryKey("mac", "chat", "workspace")
        val archive = AgentKeptCodec.encode(AgentKeptSnapshot(key, listOf(prompt), false, 12))
        assertFalse(archive.toString().contains(id))
        assertFalse(archive.toString().contains(fixture.data))
        assertTrue(requireNotNull(AgentKeptCodec.decode(archive, key)).rows.single().recordedImages.isEmpty())
        val many = JSONObject().put("images", JSONArray(List(1025) { entry() }))
        assertEquals(1024, many.recordedPromptImages().size)
    }

    @Test fun realRpcShapeAndCacheAreScopedToOneAttach() = runBlocking {
        var pending: ByteArray? = null
        val calls = mutableListOf<String>()
        val rpc = AgentRpc(
            readFrame = { pending.also { pending = null } },
            sendFrame = { packet ->
                val envelope = JSONObject(packet.decodeToString())
                assertEquals("_acpmux/attachment", envelope.getString("method"))
                val params = envelope.getJSONObject("params")
                assertEquals(2, params.length())
                assertEquals(id, params.getString("id"))
                calls.add(params.getString("sessionId"))
                pending = JSONObject().put("id", envelope.getInt("id")).put("result", reply())
                    .toString().toByteArray()
            },
        )
        fun loader(chat: String) = AgentPromptImages(chat, "pinned", { it === row }) { method, params, mac ->
            assertEquals("pinned", mac)
            rpc.request(method, params)
        }
        val first = loader("chat")
        val reads = List(4) { async { first.readSize() } }
        assertEquals(List(4) { bytes.size }, reads.awaitAll())
        assertNull(first.readSize(row.copy()))
        assertNull(first.readSize(photo = image.copy(id = "c".repeat(64))))
        assertEquals(bytes.size, loader("other").readSize())
        assertEquals(bytes.size, loader("chat").readSize())
        assertEquals(listOf("chat", "other", "chat"), calls)
    }

    @Test fun refusalsMalformedPayloadsAndFailedDecodesAreRetryable() = runBlocking {
        val bad = listOf(
            JSONObject(), reply().put("mimeType", "application/pdf"), reply().put("data", "broken==="),
            reply().put("data", "YQ=="), reply().put("data", fixture.data + "\n"),
            reply().put("data", "A".repeat(8 * 1024 * 1024 + 4)),
        )
        var count = 0
        val loader = AgentPromptImages("chat", "mac", { true }) { _, _, _ ->
            when (val n = count++) {
                0 -> throw AgentRefusal()
                in 1..bad.size -> bad[n - 1]
                else -> reply()
            }
        }
        repeat(bad.size + 1) { assertNull(loader.readSize()) }
        assertNull(loader.read<Int>(row, image) { _, _ -> null })
        assertEquals(bytes.size, loader.readSize())
        assertEquals(bytes.size, loader.readSize())
        assertEquals(bad.size + 3, count)
    }

    @Test fun cancellationAndStaleRepliesNeverPopulateTheCache() = runBlocking {
        var selected = true
        var count = 0
        val started = CompletableDeferred<Unit>()
        val closed = CompletableDeferred<Unit>()
        val loader = AgentPromptImages("chat", "mac", { selected }) { _, _, _ ->
            when (++count) {
                1 -> try {
                    started.complete(Unit)
                    awaitCancellation()
                } finally {
                    closed.complete(Unit)
                }
                2 -> { selected = false; reply() }
                else -> reply()
            }
        }
        val opening = launch { loader.readSize() }
        withTimeout(5_000L) { started.await() }
        opening.cancelAndJoin()
        assertTrue(closed.isCompleted)
        assertNull(loader.readSize())
        assertNull(loader.readSize())
        selected = true
        assertEquals(bytes.size, loader.readSize())
        selected = false
        assertNull(loader.readSize())
        assertEquals(3, count)
    }

    @Test fun attachmentReplyHasAnIndependentWireLimit() = runBlocking {
        val rpc = AgentRpc(readFrame = { ByteArray(agentPhotoPacketLimit + 1) }, sendFrame = {})
        try {
            rpc.request("_acpmux/attachment", JSONObject())
            fail("Oversized attachment packet was accepted")
        } catch (error: IOException) {
            assertEquals("Invalid agent message size.", error.message)
        }
    }
}
