package dev.cmux.android

import androidx.compose.ui.geometry.Offset
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class StreamPointerDeviceTest {
    @Before fun initialize() = LinkTransport.init(InstrumentationRegistry.getInstrumentation().targetContext)

    @Test fun cursorCapabilitiesAreAcceptedByRustAndDelivered() {
        val sent = mutableListOf<String>()
        val input = StreamInput(false) { sent += it }
        input.drawPointers()
        val caps = JSONObject(sent.single())
        assertEquals("caps", caps.getString("t"))
        assertEquals("telepointers,cursor-shape", caps.getString("s"))
    }

    @Test fun telepointersStaySeparateFromLocalInputPointer() {
        val input = StreamInput(false) {}
        input.move(Offset(0.2f, 0.3f), 0)
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.8,\"y\":0.7},\"agent\":{\"x\":0.1,\"y\":0.2},\"shape\":\"shape-1\"}")
        assertEquals(Offset(0.2f, 0.3f), input.pointer)
        assertEquals(Offset(0.8f, 0.7f), input.remotePerson)
        assertEquals(Offset(0.1f, 0.2f), input.remoteAgent)
        assertEquals("shape-1", input.activeCursorShapeId)
        input.close()
    }

    @Test fun malformedOrOversizedCursorShapeIsIgnored() {
        val input = StreamInput(false) {}
        input.receive("{\"t\":\"cursor\",\"cursor\":{\"id\":\"bad\",\"png\":\"%%\",\"w\":2,\"h\":1,\"hx\":0,\"hy\":0,\"pw\":1,\"ph\":1}}")
        assertNull(input.cursorShape)
    }

    @Test fun aValidatedPngDecodesWhileAnOversizedOneIsRejectedBeforeDrawing() {
        val input = StreamInput(false) {}
        fun receive(width: Int) {
            val bitmap = android.graphics.Bitmap.createBitmap(width, 2, android.graphics.Bitmap.Config.ARGB_8888)
            val png = java.io.ByteArrayOutputStream()
            bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, png)
            bitmap.recycle()
            val shape = JSONObject().put("id", "arrow-$width")
                .put("png", android.util.Base64.encodeToString(png.toByteArray(), android.util.Base64.NO_WRAP))
                .put("w", 0.01).put("h", 0.02).put("hx", 0.0).put("hy", 0.0).put("pw", 12).put("ph", 18)
            input.receive(JSONObject().put("t", "cursor").put("cursor", shape).toString())
        }
        receive(257)
        assertNull(input.cursorShape)
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.5,\"y\":0.5},\"shape\":\"arrow-2\"}")
        receive(2)
        assertNotNull(input.cursorShape)
        assertEquals("arrow-2", input.cursorShape?.id)
        input.close()
    }
    @Test fun rustCursorCacheRetainsUnknownAndReusesEarlierShape() {
        val input = StreamInput(false) {}
        fun receiveShape(id: String) {
            val bitmap = android.graphics.Bitmap.createBitmap(2, 2, android.graphics.Bitmap.Config.ARGB_8888)
            val bytes = java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
            bitmap.recycle()
            val shape = JSONObject().put("id", id)
                .put("png", android.util.Base64.encodeToString(bytes.toByteArray(), android.util.Base64.NO_WRAP))
                .put("w", 0.01).put("h", 0.02).put("hx", 0.0).put("hy", 0.0).put("pw", 28).put("ph", 40)
            input.receive(JSONObject().put("t", "cursor").put("cursor", shape).toString())
        }
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.5,\"y\":0.5},\"shape\":\"a\"}")
        receiveShape("a")
        assertEquals("a", input.cursorShape?.id)
        receiveShape("b")
        assertEquals("a", input.cursorShape?.id)
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.5,\"y\":0.5},\"shape\":\"b\"}")
        assertEquals("b", input.cursorShape?.id)
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.5,\"y\":0.5},\"shape\":\"missing\"}")
        assertEquals("b", input.cursorShape?.id)
        input.receive("{\"t\":\"telepointers\",\"person\":{\"x\":0.5,\"y\":0.5},\"shape\":\"a\"}")
        assertEquals("a", input.cursorShape?.id)
        input.close()
    }

    @Test fun rustCursorPlacementUsesFramePixelsAndHotspot() {
        val input = StreamInput(false) {}
        val bitmap = android.graphics.Bitmap.createBitmap(2, 2, android.graphics.Bitmap.Config.ARGB_8888)
        val bytes = java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        bitmap.recycle()
        val shape = JSONObject().put("id", "a")
            .put("png", android.util.Base64.encodeToString(bytes.toByteArray(), android.util.Base64.NO_WRAP))
            .put("w", 0.02).put("h", 0.04).put("hx", 0.25).put("hy", 0.5).put("pw", 28).put("ph", 40)
        input.receive(JSONObject().put("t", "telepointers").put("person", JSONObject().put("x", 0.5).put("y", 0.5)).put("shape", "a").toString())
        input.receive(JSONObject().put("t", "cursor").put("cursor", shape).toString())
        val placement = input.cursorPlacement(input.cursorShape!!, Offset(0.5f, 0.5f), StreamRect(1000, 500))
        assertNotNull(placement)
        assertEquals(495f, placement!!.x, 0.01f)
        assertEquals(240f, placement.y, 0.01f)
        assertEquals(20f, placement.width, 0.01f)
        assertEquals(20f, placement.height, 0.01f)
        assertEquals(20f / 28f, placement.pixelsPerPoint, 0.001f)
        input.close()
    }

    @Test fun displayedCursorSurvivesRustEvictionWhileAwaitingAnotherShape() {
        val bitmap = android.graphics.Bitmap.createBitmap(2, 2, android.graphics.Bitmap.Config.ARGB_8888)
        val first = StreamCursorShape("first", bitmap, 0.02f, 0.04f, 0f, 0f, 8f, 8f)
        StreamCursorCache().use { cache ->
            assertNull(cache.select(first.id))
            assertEquals(first, cache.add(first))
            assertEquals(first, cache.select("waiting"))
            repeat(129) { assertEquals(first, cache.add(first.copy(id = "other-$it"))) }
            val next = first.copy(id = "waiting")
            assertEquals(next, cache.add(next))
            assertEquals(next, cache.select(first.id))
            cache.reset()
            assertNull(cache.select("waiting"))
        }
    }
}
