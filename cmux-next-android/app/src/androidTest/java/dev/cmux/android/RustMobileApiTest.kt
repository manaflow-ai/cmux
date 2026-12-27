package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Run on the device so these assertions cross the packaged ARM/x86 JNI boundary. */
@RunWith(AndroidJUnit4::class)
class RustMobileApiTest {
    @Test fun feedsUseTheSharedReplyFixture() {
        val answer = RustMobileApi.feedPush("answer_for_action", """{"action":"FEED_REPLY","text":"  hi  "}""")
        assertEquals("hi", JSONObject(answer).getJSONObject("value").getString("text"))
    }

    @Test fun screenAndAuthAreLinked() {
        val screen = RustMobileApi.screen("screen_ticket_outbound", """{"signal":{"type":"bye"}}""")
        assertTrue(screen.contains("bye"))
        assertTrue(JSONObject(RustMobileApi.installAuth("profile", """{"kind":"ios"}""")).length() > 0)
    }
}
