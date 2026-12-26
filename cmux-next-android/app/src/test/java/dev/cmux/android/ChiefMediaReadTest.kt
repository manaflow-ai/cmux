package dev.cmux.android

import java.io.IOException
import java.util.Base64
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ChiefMediaReadTest {
    @get:Rule val folder = TemporaryFolder()

    private val abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private fun part() = JSONObject().put("hash", abc).put("byte_count", 3)
    private fun chunk(text: String, offset: Int = 0) = part().put("offset", offset)
        .put("data", Base64.getEncoder().encodeToString(text.toByteArray()))
        .put("eof", offset + text.length == 3)

    @Test fun completeReadsStayBoundToOwnerMacAndConversation() = runBlocking {
        var calls = 0
        suspend fun read(owner: String = "a", mac: String = "m", room: String = "r") =
            readChiefMedia({ cmd, params ->
                assertEquals("conversation-attachment-read", cmd)
                assertEquals(256 * 1024, params.getInt("length"))
                assertEquals(0, params.getInt("offset"))
                assertEquals(room, params.getString("conversation"))
                assertEquals(abc, params.getString("hash"))
                assertFalse(params.has("variant"))
                calls++
                chunk("abc")
            }, folder.root, owner, mac, room, part())
        val first = read()
        assertEquals(first, read())
        assertEquals(1, calls)
        first.writeText("bad")
        assertEquals("abc", read().readText())
        assertNotEquals(first, read(owner = "other"))
        assertNotEquals(first, read(mac = "second"))
        assertNotEquals(first, read(room = "different"))
        assertEquals(5, calls)
    }

    @Test fun concurrentViewsOfTheSameAttachmentCoalesce() = runBlocking {
        val calls = java.util.concurrent.atomic.AtomicInteger()
        val copies = List(8) {
            async {
                readChiefMedia({ _, _ ->
                    calls.incrementAndGet()
                    chunk("abc")
                }, folder.root, "a", "m", "r", part())
            }
        }.awaitAll()
        assertEquals(1, calls.get())
        assertEquals(1, copies.distinct().size)
        assertEquals("abc", copies.first().readText())
    }

    @Test fun linkLossResumesFromVerifiedLength() = runBlocking {
        val offsets = mutableListOf<Int>()
        suspend fun read() = readChiefMedia({ _, params ->
            val offset = params.getInt("offset")
            offsets.add(offset)
            when (offsets.size) {
                1 -> chunk("a")
                2 -> throw IOException("Test disconnect")
                else -> chunk("bc", offset)
            }
        }, folder.root, "a", "m", "r", part())
        try {
            read()
            fail("An interrupted read should not publish an attachment")
        } catch (_: IOException) {
            assertEquals(listOf(0, 1), offsets)
        }
        assertEquals("abc", read().readText())
        assertEquals(listOf(0, 1, 1), offsets)
    }

    @Test fun posterIsReadByOriginalHashAndVerifiedByItsOwnDigest() = runBlocking {
        val original = "1".repeat(64)
        val video = JSONObject().put("hash", original).put("poster", part())
        val result = readChiefMedia({ _, request ->
            assertEquals(original, request.getString("hash"))
            assertEquals("poster", request.getString("variant"))
            chunk("abc")
        }, folder.root, "a", "m", "r", video, poster = true)
        assertEquals(abc, result.name)
        assertEquals("abc", result.readText())
    }

    @Test fun invalidBoundsOrDigestNeverPublishAFile() {
        listOf(
            chunk("abc").put("offset", 1), chunk("abc").put("hash", "0".repeat(64)),
            chunk("abc").put("byte_count", 4), chunk("a").put("eof", true),
            chunk(""), chunk("abcd"), chunk("abc").put("data", "%%%%"),
        ).forEach { response ->
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { readChiefMedia({ _, _ -> response }, folder.root, "a", "m", "r", part()) }
            }
        }
        assertThrows(IOException::class.java) {
            runBlocking { readChiefMedia({ _, _ -> chunk("bad") }, folder.root, "a", "m", "r", part()) }
        }
        assertFalse(folder.root.walk().any { it.isFile && it.length() > 0 })
    }

    @Test fun invalidRequestsNeverReadFromMac() {
        listOf(
            part().put("byte_count", 0), part().put("byte_count", -1), part().put("byte_count", Long.MAX_VALUE),
            part().put("hash", "../escape"), part().put("hash", "a".repeat(63)),
        ).forEach { invalid ->
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking {
                    readChiefMedia({ _, _ -> error("Unexpected request") }, folder.root, "a", "m", "r", invalid)
                }
            }
        }
    }
}
