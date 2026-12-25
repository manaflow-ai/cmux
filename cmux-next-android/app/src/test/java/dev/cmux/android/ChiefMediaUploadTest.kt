package dev.cmux.android

import java.io.ByteArrayInputStream
import java.io.IOException
import java.util.Base64
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefMediaUploadTest {
    private val digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private fun stored(hash: String = digest, size: Long = 3L, mime: String = "text/plain") =
        JSONObject().put("hash", hash).put("byte_count", size).put("mime_type", mime)

    @Test fun existingOwnerRecordWinsWithNoSecondOpen() = runBlocking {
        var opens = 0
        val result = sendChiefMedia({ method, params ->
            assertEquals("conversation-attachment-upload", method)
            assertEquals("begin", params.getString("op"))
            assertEquals("chief", params.getString("conversation"))
            assertEquals(digest, params.getString("sha256"))
            assertEquals(3, params.getInt("byte_count"))
            assertEquals("note.txt", params.getString("name"))
            JSONObject().put("upload", JSONObject.NULL).put("stored", stored())
        }, "chief", "../note.txt", "application/octet-stream", ChiefMediaProperties()) {
            opens++
            "abc".byteInputStream()
        }
        assertEquals(1, opens)
        assertEquals("text/plain", result.getString("mime_type"))
        assertEquals("attachment", result.getString("type"))
        assertEquals(digest, result.getString("hash"))
        assertFalse(result.has("sha256"))
    }

    @Test fun shortReadsChunkAtTwoMiBAndPosterStartsAtZero() = runBlocking {
        val bytes = ByteArray(2 * 1024 * 1024 + 17) { it.toByte() }
        val lengths = mutableListOf<Int>()
        val offsets = mutableListOf<Long>()
        val original = feedFingerprint(bytes.inputStream())
        val result = sendChiefMedia({ _, params ->
            when (params.getString("op")) {
                "begin" -> {
                    assertEquals(digest, params.getJSONObject("poster").getString("sha256"))
                    assertEquals(3, params.getJSONObject("poster").getInt("byte_count"))
                    JSONObject().put("upload", "slot").put("needs", JSONArray().put("original").put("poster"))
                }
                "chunk" -> {
                    assertEquals("slot", params.getString("upload"))
                    val chunk = Base64.getDecoder().decode(params.getString("data"))
                    val offset = params.getLong("offset")
                    offsets.add(offset)
                    lengths.add(chunk.size)
                    if (params.getString("piece") == "poster") assertEquals("abc", String(chunk))
                    else assertArrayEquals(bytes.copyOfRange(offset.toInt(), offset.toInt() + chunk.size), chunk)
                    JSONObject().put("received", offset + chunk.size)
                }
                "commit" -> JSONObject().put("stored", stored(original.digest, original.length, "video/mp4")
                    .put("poster", stored(mime = "image/jpeg")))
                else -> error("Unexpected upload step")
            }
        }, "chief", "clip.mp4", "video/mp4", ChiefMediaProperties(640, 360, 900, "abc".toByteArray())) {
            object : ByteArrayInputStream(bytes) {
                override fun read(buffer: ByteArray, off: Int, len: Int): Int =
                    super.read(buffer, off, minOf(701, len))
            }
        }
        assertEquals(listOf(2097152, 17, 3), lengths)
        assertEquals(listOf(0L, 2097152L, 0L), offsets)
        assertEquals(digest, result.getJSONObject("poster").getString("hash"))
        assertEquals(640, result.getInt("width"))
        assertEquals(360, result.getInt("height"))
        assertEquals(900, result.getInt("duration_ms"))
    }

    @Test fun pickerFailureIsPermanentButLinkLossCanRetry() {
        assertThrows(IllegalStateException::class.java) {
            runBlocking {
                sendChiefMedia({ _, _ -> error("Unexpected request") }, "chief", "x", "text/plain",
                    ChiefMediaProperties()) { throw IOException() }
            }
        }
        for (failure in listOf(IOException(), CancellationException())) {
            val steps = mutableListOf<String>()
            assertThrows(failure.javaClass) {
                runBlocking {
                    sendChiefMedia({ _, params ->
                        val op = params.getString("op")
                        steps += op
                        when (op) {
                            "begin" -> JSONObject().put("upload", "slot")
                            "cancel" -> JSONObject()
                            else -> throw failure
                        }
                    }, "chief", "x", "text/plain", ChiefMediaProperties()) { "abc".byteInputStream() }
                }
            }
            assertEquals(listOf("begin", "chunk", "cancel"), steps)
        }
    }

    @Test fun changedOrTruncatedPickerDataCannotCommit() {
        for (second in listOf("ab", "abd", "abcd", "abc")) {
            val steps = mutableListOf<String>()
            var opens = 0
            assertThrows(IllegalStateException::class.java) {
                runBlocking {
                    sendChiefMedia({ _, params ->
                        val op = params.getString("op")
                        steps += op
                        when (op) {
                            "begin" -> JSONObject().put("upload", "slot")
                            "chunk" -> JSONObject().put("received", if (second == "abc") 2 else 3)
                            "cancel" -> JSONObject()
                            else -> error("Unexpected upload step")
                        }
                    }, "chief", "x", "text/plain", ChiefMediaProperties()) {
                        (if (opens++ == 0) "abc" else second).byteInputStream()
                    }
                }
            }
            assertFalse("commit" in steps)
            assertEquals("cancel", steps.last())
        }
    }

    @Test fun mismatchedStoredHashAndEmptyInputAreRejected() {
        for (text in listOf("", "abc")) {
            var requested = false
            assertThrows(IllegalStateException::class.java) {
                runBlocking {
                    sendChiefMedia({ _, _ ->
                        requested = true
                        JSONObject().put("stored", stored("1".repeat(64)))
                    }, "chief", "x", "text/plain", ChiefMediaProperties()) { text.byteInputStream() }
                }
            }
            assertEquals(text.isNotEmpty(), requested)
        }
    }

    @Test fun providerTypesUseNonExecutableFallbacks() {
        assertEquals("application/octet-stream", chiefUploadType("image/svg+xml", FeedArtifactKind.Html))
        assertEquals("text/plain", chiefUploadType("text/html", FeedArtifactKind.Html))
        assertEquals("image/jpeg", chiefUploadType("image/jpg", FeedArtifactKind.Image))
        assertEquals("text/csv", chiefUploadType("text/csv; charset=utf-8", FeedArtifactKind.Text))
    }
}
