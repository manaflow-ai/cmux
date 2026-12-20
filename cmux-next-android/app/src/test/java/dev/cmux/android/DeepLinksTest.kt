package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DeepLinksTest {
    private val ws = "ws_0123456789abcdef0123456789abcdef"

    @Test fun onlyAppLinksAreHandedToTheCatalog() {
        for (url in listOf(
            "cmux-next://workspace/$ws", "cmux://auth-callback?code=x", "cmux-dev://chat-send?text=hello",
            "cmux://user@workspace/$ws", "cmux://workspace:443/$ws", "https://cmux.com:443/link/workspace/$ws",
            "https://cmux.com@invalid.test/link/workspace/$ws", "https://cmux.com.evil.test/link/workspace/$ws",
            "https://cmux.com/pair?i=value", "https://cmux.com/en/terms", "cmux://workspace/%XX",
            "https://cmux.com/link/signout/yes", "cmux://agent/" + "a".repeat(16384),
        )) {
            assertNull(mobileLink(url) { _, _ -> error("Unexpected catalog access") })
        }
    }

    @Test fun mobileWrappersSelectOnlyResources() {
        val base = "cmux://workspace/$ws"
        for (url in listOf(
            base, "CMUX://WORKSPACE/$ws", "cmux-nightly://workspace/$ws", "cmux-dev-my-tag://workspace/$ws",
            "https://www.cmux.com/ja/link/workspace/$ws", "https://cmux.com/zh-CN/link/workspace/$ws?command=x",
        )) {
            assertEquals("workspace:$ws", mobileLink(url) { op, address ->
                assertEquals("parse", op)
                assertEquals(base, address)
                JSONObject("""{"workspace":{"_0":"$ws"}}""")
            })
        }
        assertNull(mobileLink(base) { _, _ -> null })
        assertNull(mobileLink(base) { _, _ -> JSONObject("""{"legacyWorkspace":{"workspace":"old"}}""") })
    }

    @Test fun conversationAndMessageAreValidatedTogether() {
        assertEquals("conversation:c1", mobileLink("cmux://conversation/c1/message/m-2") { op, url ->
            assertEquals("parse", op)
            assertEquals("cmux://session/c1#turn-m-2", url)
            JSONObject("""{"session":{"_0":"c1","turn":"m-2"}}""")
        })
        assertNull(mobileLink("cmux://conversation/c1/message/in%20valid") { _, _ -> null })
    }

    @Test fun webAddressesUseTheCorrespondingCatalogOperation() {
        val group = "https://cloud-api.cmux.dev/g/grp_abcdefghij0123456789/w/$ws"
        assertEquals("workspace:$ws", mobileLink(group) { op, url ->
            assertEquals("groupWeb", op)
            assertEquals(group, url)
            JSONObject("""{"group":{"_0":"grp_abcdefghij0123456789","workspace":"$ws"}}""")
        })
        val web = "https://cmux.com/ja/deeplink/agent?harness=codex&session=s1"
        assertEquals("agent:s1", mobileLink(web) { op, url ->
            assertEquals("agentWeb", op)
            assertEquals(web, url)
            JSONObject("""{"agent":{"harness":"codex","session":"s1"}}""")
        })
    }

    @Test fun feedEventLinksOpenFeedWithoutAguessedSession() {
        val event = "q-terminal-01"
        assertEquals("feed-$event", mobileLink("cmux://feed/$event") { _, _ ->
            error("Feed event links must not query the deep-link catalog")
        })
        assertEquals("feed-$event", mobileLink("cmux://feed/feed-$event") { _, _ ->
            error("Feed event links must not query the deep-link catalog")
        })
        assertNull(mobileLink("cmux://feed/../secret") { _, _ -> error("unexpected catalog access") })
        assertNull(mobileLink("cmux://feed/%2Fsecret") { _, _ -> error("unexpected catalog access") })
        assertNull(mobileLink("cmux://feed/feed-action-allow-$event") { _, _ ->
            error("decision links must remain private PendingIntent capabilities")
        })
        assertNull(mobileLink("cmux://feed/feed-answer-0-$event") { _, _ ->
            error("answer links must remain private PendingIntent capabilities")
        })
    }
}
