package dev.cmux.android

import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MacAppearanceFeedTest {
    private fun frame(background: String = "#101010", wallpaper: Pair<String, Int>? = null): ByteArray {
        val theme = JSONObject().put("background", background).put("foreground", "#eeeeee")
            .put("palette", (0 until 8).map { "#${it.toString(16).repeat(6)}" })
            .put("accent", "neutral").put("background_opacity", 1.0)
        return JSONObject().put("theme", theme).put("wallpaper", wallpaper?.let {
            JSONObject().put("id", it.first).put("bytes", it.second).put("tint_opacity", .6)
        } ?: JSONObject.NULL).apply {
            if (wallpaper != null) put("chat", JSONObject().put("background", background)
                .put("foreground", "#eeeeee").put("wallpaper", wallpaper.first))
        }.toString().toByteArray()
    }

    @Test fun wallpaperMustBeNamedByTheChatLookInTheSameFrame() {
        val frame = JSONObject(String(frame(wallpaper = "abcd" to 12)))
        assertNotNull(MacAppearance.decode(frame.toString().toByteArray())?.chatWallpaper)
        frame.getJSONObject("chat").put("wallpaper", "face")
        assertNull(MacAppearance.decode(frame.toString().toByteArray())!!.chatWallpaper)
        frame.remove("chat")
        assertNull(MacAppearance.decode(frame.toString().toByteArray())!!.chatWallpaper)
    }

    @Test fun decodesAndRoundTripsAppearanceFields() {
        val payload = JSONObject(String(frame())).apply {
            put("terminal", listOf("background = #101010", "foreground = #eeeeee"))
            put("chat", JSONObject().put("background", "#202020").put("foreground", "#fafafa")
                .put("background_opacity", .55).put("wallpaper", "abcdef")
                .put("bubbles", JSONObject().put("sent", "#123456")))
        }
        val appearance = MacAppearance.decode(payload.toString().toByteArray())
        assertNotNull(appearance)
        assertEquals("#101010", appearance!!.theme.background)
        assertEquals(8, appearance.theme.palette.size)
        assertEquals(listOf("background = #101010", "foreground = #eeeeee"), appearance.terminal)
        assertEquals("abcdef", appearance.chat?.wallpaper)
        assertEquals("#123456", appearance.chat?.bubbles?.sent)
        assertNotNull(MacAppearance.decode(appearance.encode()))
    }

    @Test fun malformedThemeIsRejectedWithoutChangingState() {
        val malformed = JSONObject().put("theme", JSONObject().put("background", "#123456")
            .put("foreground", "#ffffff").put("palette", listOf("#000000")))
        assertNull(MacAppearance.decode(malformed.toString().toByteArray()))
        assertNull(MacAppearance.decode("{}".toByteArray()))
    }

    @Test fun verifiedRequiresExactLengthAndSha256() {
        val bytes = "wallpaper".toByteArray()
        val id = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val wallpaper = MacAppearanceWallpaper(id, bytes.size, .6)
        assertArrayEquals(bytes, MacAppearanceFeed.verified(bytes, wallpaper))
        assertNull(MacAppearanceFeed.verified(bytes + byteArrayOf(1), wallpaper))
        assertNull(MacAppearanceFeed.verified(bytes, wallpaper.copy(id = "0".repeat(64))))
    }

    @Test fun cacheKeepsOnlyOneChatWallpaperAndDropsLegacyWallpaperFiles() {
        val folder = Files.createTempDirectory("cmux-appearance-").toFile()
        try {
            val cache = MacAppearanceCache(folder)
            File(folder, "wallpaper-old.img").writeText("old")
            val appearance = MacAppearance.decode(frame())!!
            cache.save(appearance)
            assertFalse(File(folder, "wallpaper-old.img").exists())
            cache.saveChatWallpaper(byteArrayOf(1, 2), "a1")
            cache.saveChatWallpaper(byteArrayOf(3), "b2")
            assertFalse(cache.hasChatWallpaper("a1"))
            assertArrayEquals(byteArrayOf(3), cache.chatWallpaper("b2") ?: byteArrayOf())
            cache.clear()
            assertNull(cache.load())
            assertFalse(cache.hasChatWallpaper("b2"))
        } finally {
            folder.deleteRecursively()
        }
    }

    @Test fun cachedWallpaperIsHashReverifiedBeforeItReachesTheUi() {
        val folder = Files.createTempDirectory("cmux-appearance-").toFile()
        try {
            val id = "a".repeat(64)
            val payload = JSONObject(String(frame())).apply {
                put("wallpaper", JSONObject().put("id", id).put("bytes", 3).put("tint_opacity", .6))
                put("chat", JSONObject().put("background", "#202020").put("foreground", "#fafafa").put("wallpaper", id))
            }
            val appearance = MacAppearance.decode(payload.toString().toByteArray())!!
            val cache = MacAppearanceCache(folder)
            cache.save(appearance)
            cache.saveChatWallpaper(byteArrayOf(1, 2, 3), id)
            val store = MacAppearanceThemeStore(cache)
            assertNull(store.chatWallpaperBytes)
            assertFalse(cache.hasChatWallpaper(id))
        } finally {
            folder.deleteRecursively()
        }
    }

    @Test fun focusedMacOnlyAppliesAndWallpaperIsFetchedOnce() = runBlocking {
        val folder = Files.createTempDirectory("cmux-appearance-").toFile()
        val bytes = "wallpaper".toByteArray()
        val id = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val store = MacAppearanceThemeStore(MacAppearanceCache(folder))
        val feed = MacAppearanceFeed(store, scope = this)
        try {
            feed.focus("mac-a")
            feed.apply(frame("#101010"), "mac-a")
            feed.apply(frame("#202020"), "mac-b")
            assertEquals("#101010", store.appearance?.theme?.background)
            feed.focus("mac-b")
            assertEquals("#202020", store.appearance?.theme?.background)

            var fetches = 0
            feed.apply(frame("#202020", id to bytes.size), "mac-b") { fetches++; bytes }
            feed.pictureFetch?.join()
            assertEquals(1, fetches)
            assertArrayEquals(bytes, store.chatWallpaperBytes ?: byteArrayOf())
            feed.apply(frame("#202020", id to bytes.size), "mac-b") { fetches++; bytes }
            assertNull(feed.pictureFetch) // the cached id does not fetch again
            assertEquals(1, fetches)
        } finally {
            feed.close()
            folder.deleteRecursively()
        }
    }

    @Test fun newerFrameWinsWhenAnOlderWallpaperFetchFinishesLate() = runBlocking {
        val folder = Files.createTempDirectory("cmux-appearance-").toFile()
        val oldBytes = "old-wallpaper".toByteArray()
        val newBytes = "new-wallpaper".toByteArray()
        val oldId = MessageDigest.getInstance("SHA-256").digest(oldBytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val newId = MessageDigest.getInstance("SHA-256").digest(newBytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val oldGate = CompletableDeferred<Unit>()
        val store = MacAppearanceThemeStore(MacAppearanceCache(folder))
        val feed = MacAppearanceFeed(store, scope = this)
        try {
            feed.focus("mac")
            feed.apply(frame("#101010", oldId to oldBytes.size), "mac") {
                oldGate.await()
                oldBytes
            }
            feed.apply(frame("#202020", newId to newBytes.size), "mac") { newBytes }
            feed.pictureFetch?.join()
            oldGate.complete(Unit)
            assertEquals("#202020", store.appearance?.theme?.background)
            assertArrayEquals(newBytes, store.chatWallpaperBytes ?: byteArrayOf())
        } finally {
            oldGate.complete(Unit)
            feed.close()
            folder.deleteRecursively()
        }
    }
}
