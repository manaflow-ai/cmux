package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamWireTest {
    @Test fun workspaceConnectsOnlyByUniqueEligibleName() {
        val host = StreamHubMac("mac-id", "Pat’s Mac", true, true, "full")
        assertEquals(host, namedStreamHost("  PAT'S MAC ", listOf(host)))
        assertEquals(null, namedStreamHost("", listOf(host)))
        assertEquals(null, namedStreamHost(host.name, listOf(host, host.copy(id = "other", online = false))))
        assertEquals(null, namedStreamHost(host.name, listOf(host.copy(access = "none"))))
        assertEquals(null, namedStreamHost(host.name, listOf(host.copy(online = false))))
        assertEquals(null, namedStreamHost(host.name, listOf(host.copy(shared = false))))
    }

    @Test fun editingCommandsRunOnlyOnPress() {
        assertEquals("KeyA", StreamWire.key("SelectAll", true).getString("code"))
        assertEquals(8, StreamWire.key("SelectAll", true).getInt("modifiers"))
        assertEquals("SelectAll",
            StreamWire.key("SelectAll", true).getJSONArray("edit_commands").getJSONObject(0).getString("name"))
        assertEquals(0, StreamWire.key("SelectAll", false).getJSONArray("edit_commands").length())
    }

    @Test fun aspectFitNormalizesInputInPictureSpace() {
        val portrait = StreamRect(400, 800)
        val landscape = StreamRect(1600, 900)
        assertEquals(0.5f to 0.5f, portrait.fraction(200f, 400f, landscape))
        assertEquals(0f to 0f, portrait.fraction(0f, 287.5f, landscape))
        assertEquals(1f to 1f, portrait.fraction(500f, 800f, landscape))
        assertEquals(0f to 0.5f, landscape.fraction(-20f, 450f, portrait))
        assertEquals(1f to 1f, landscape.fraction(1025f, 900f, portrait))
        assertEquals(0f to 0f, StreamRect(0, 1).fraction(0f, 0f, landscape))
    }

    @Test fun openAdvertisesBoundedScaleAndOnlySupportedCodec() {
        val open = StreamWire.open("s73", StreamRect(1200, 2400).screen(3f))
        assertEquals("rb.open", open.getString("t"))
        assertEquals("s73", open.getString("tab"))
        assertEquals("phone", open.getString("viewer"))
        assertEquals(400, open.getJSONObject("screen").getInt("css_width"))
        assertEquals(800, open.getJSONObject("screen").getInt("css_height"))
        assertEquals(2.0, open.getJSONObject("screen").getDouble("scale"), 0.0)
        val codecs = open.getJSONObject("caps").getJSONArray("codecs")
        assertEquals(1, codecs.length())
        assertEquals("h264", codecs.getString(0))
        assertEquals(64, StreamRect(30, 30).screen(2f).getInt("css_width"))
    }

    @Test fun newPageRequestsRequireUserGestureAndAWebUrl() {
        val event = org.json.JSONObject().put("url", "https://example.org/docs")
        assertEquals(null, StreamWire.newTabUrl(event))
        event.put("user_gesture", true)
        assertEquals("https://example.org/docs", StreamWire.newTabUrl(event))
        for (bad in listOf("file:///demo", "intent://demo", "https://name@example.org", "not a URL")) {
            assertEquals(null, StreamWire.newTabUrl(event.put("url", bad)))
        }
        assertEquals("s123", StreamWire.surface("123"))
        assertEquals("s123", StreamWire.surface("s123"))
    }

    @Test fun releaseDoesNotLeaveAButtonDown() {
        assertEquals(1, StreamWire.pointer("down", 1f, 2f).getInt("buttons"))
        assertEquals(1, StreamWire.pointer("move", 1f, 2f).getInt("buttons"))
        assertEquals(0, StreamWire.pointer("up", 1f, 2f).getInt("buttons"))
        assertEquals("home", StreamWire.button("home").getString("button"))
        assertTrue(StreamWire.key("Enter", true).getBoolean("down"))
        assertEquals("\r", StreamWire.key("Enter", false).getString("text"))
        val ime = StreamWire.text("a\"😀\n")
        assertEquals("a\"😀\n", ime.getString("text"))
        assertTrue(ime.has("replacement") && ime.isNull("replacement"))
    }
}
