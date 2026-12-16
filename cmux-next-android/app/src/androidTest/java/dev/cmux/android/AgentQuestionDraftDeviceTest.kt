package dev.cmux.android

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class AgentQuestionDraftDeviceTest {
    @Test fun feedAndChatRestoreNumericChoicesOnlyForTheSameActiveAccountAndRequest() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val name = "draft-test-" + UUID.randomUUID()
        val prefs = app.getSharedPreferences(name, Context.MODE_PRIVATE)
        val first = AccountPreferenceLease(prefs, "first")
        val second = AccountPreferenceLease(prefs, "next")
        try {
            val row = AgentRow("ask", AgentRowKind.QUESTION, "Pick a channel",
                questions = FeedSamples.questions, permissionId = "one", permissionFingerprint = "opaque-request-sentinel")
            val owner = questionOwner("same-team", "same-mac", "same-session")
            val answers = mapOf("channel" to AgentAnswer(setOf("rc")),
                "notes" to AgentAnswer(setOf("transport", "feed"), "private free text"))
            AgentQuestionDraftStore(prefs).save(row, owner, 2, answers)
            assertTrue(prefs.all.isEmpty())
            val feed = AgentQuestionDraftStore(first)
            feed.save(row, owner, 2, answers)
            val stored = prefs.all.entries.single()
            val key = stored.key
            assertTrue(key.startsWith("agent-question-draft.v1."))
            assertTrue(key.removePrefix("agent-question-draft.v1.").matches(Regex("[0-9a-f]{64}")))
            val payload = JSONObject(stored.value as String)
            assertEquals(setOf("fingerprint", "activeItem", "items"), payload.keys().asSequence().toSet())
            assertTrue(payload.getString("fingerprint").matches(Regex("[0-9a-f]{64}")))
            assertFalse(payload.getString("fingerprint") == row.permissionFingerprint)
            for (text in listOf("same-team", "same-mac", "same-session", "private free text", "transport", "opaque-request-sentinel")) {
                assertFalse(stored.toString().contains(text))
            }
            val chat = AgentQuestionDraftStore(first)
            val restored = requireNotNull(chat.load(row, owner))
            assertEquals(2, restored.activeItem)
            assertEquals("Notify", row.questions[restored.activeItem].header)
            assertEquals(AgentAnswer(setOf("transport", "feed")), restored.answers["notes"])
            assertNull(chat.load(row, questionOwner("other", "same-mac", "same-session")))
            assertNull(chat.load(row.copy(permissionId = "two"), owner))
            assertNull(AgentQuestionDraftStore(second).load(row, owner))
            chat.clear(row, owner)
            assertNull(feed.load(row, owner))
            first.close()
            feed.save(row, owner, 1, answers)
            assertTrue(prefs.all.isEmpty())
        } finally {
            first.close()
            second.close()
            app.deleteSharedPreferences(name)
        }
    }
}
