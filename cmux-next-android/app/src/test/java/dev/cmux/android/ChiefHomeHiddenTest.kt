package dev.cmux.android

import java.time.Instant
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefHomeHiddenTest {
    private val time = Instant.parse("2026-11-24T01:02:03.123456789Z")
    private val row = HomeConversation("a", "Private name", "Private message", activity = time, pinned = true, chief = true)
    private val key = HomeHidden.key("ab", "c")

    @Test fun newerActivityRestoresConversationWithoutChangingDirectory() {
        val raw = listOf(row)
        val hidden = HomeHidden().hiding(row)
        assertTrue(hidden.visible(raw).isEmpty())
        assertTrue(hidden.visible(listOf(row.copy(activity = time.minusSeconds(1)))).isEmpty())
        val newer = row.copy(activity = time.plusNanos(1))
        assertEquals(listOf(newer), hidden.visible(listOf(newer)))
        assertEquals("a", homeRecipients(raw, emptyList()).single().id)
        assertEquals(raw, HomeHidden().visible(raw))
    }

    @Test fun undatedRowStaysHiddenUntilFirstTimestamp() {
        val undated = row.copy(activity = null)
        val hidden = HomeHidden().hiding(undated)
        val archive = JSONObject()
        hidden.write(archive, key)
        val loaded = HomeHidden.read(JSONObject(archive.toString()), key)
        assertTrue(loaded.visible(listOf(undated)).isEmpty())
        assertEquals(listOf(row), loaded.visible(listOf(row)))
    }

    @Test fun archiveIsScopedAndNeverStoresConversationContent() {
        val owner = JSONObject().put("pending", 3)
        val hidden = HomeHidden().hiding(row)
        hidden.write(owner, key)
        assertEquals(hidden, HomeHidden.read(owner, key))
        assertEquals(time.toString(), owner.getJSONObject(key).getString(row.id))
        assertFalse(owner.toString().contains("Private"))
        assertEquals(HomeHidden(), HomeHidden.read(owner, HomeHidden.key("a", "bc")))
        assertEquals(HomeHidden(), HomeHidden.read(owner, HomeHidden.key("ab", "d")))
        assertEquals(HomeHidden(), HomeHidden.read(JSONObject(), key))
        HomeHidden().write(owner, key)
        assertFalse(owner.has(key))
        assertEquals(3, owner.getInt("pending"))
    }

    @Test fun malformedActivityDoesNotHideRows() {
        val owner = JSONObject().put(key, JSONObject().put("a", "invalid"))
        assertEquals(HomeHidden(), HomeHidden.read(owner, key))
    }

    @Test(expected = IllegalStateException::class)
    fun archiveBoundCountsUtf8Bytes() {
        val archive = JSONObject().put("other", "ñ".repeat(1024 * 1024))
        HomeHidden().hiding(row).write(archive, key)
    }
}
