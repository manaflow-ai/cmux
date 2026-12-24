package dev.cmux.android

import android.net.Uri
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DeepLinksDeviceTest {
    @Test fun readsSharedAgentLinkVectorsThroughThePackagedRustLibrary() {
        val schema = InstrumentationRegistry.getInstrumentation().context.assets.open("agent-link.json")
            .bufferedReader().use { JSONObject(it.readText()) }
        val cases = schema.getJSONArray("vectors")
        assertTrue(cases.length() > 10)
        for (index in 0 until cases.length()) {
            val row = cases.getJSONObject(index)
            val url = if (row.has("web")) "https://cmux.com/deeplink/agent?" + row.getString("web")
                else row.getString("link")
            val expected = row.optJSONObject("fields")?.let { "agent:" + it.getString("session") }
            assertEquals(row.getString("name"), expected, destinationForLink(Uri.parse(url)))
        }
    }

    @Test fun resourceTypesAndSessionScopesMatchThePhone() {
        val hex = "0123456789abcdef0123456789abcdef"
        for ((link, route) in listOf(
            "cmux-dev-tag://pane/pane_$hex" to "pane:pane_$hex",
            "https://cmux.com/en/link/tab/tab_$hex" to "tab:tab_$hex",
            "cmux://session/s-1#turn-t9" to "agent:s-1",
            "cmux://chief/0a1b2c3d/session/s-1" to "agent:s-1",
            "cmux://conversation/c-1/message/m-1" to "conversation:c-1",
            "https://cloud-api.cmux.dev/g/grp_abcdefghij0123456789/w/ws_$hex" to "workspace:ws_$hex",
        )) assertEquals(route, destinationForLink(Uri.parse(link)))
        for (link in listOf(
            "cmux://tab/tab_$hex#x", "cmux://tab/tab_ABC", "cmux://tab/tab_$hex/extra",
            "cmux://workspace/12345678-1234-1234-1234-123456789abc", "cmux://session/s1#unexpected",
            "cmux://conversation/x/message/no%20spaces", "cmux://chief/no/session/s-1",
        )) assertNull(destinationForLink(Uri.parse(link)))
    }
}
