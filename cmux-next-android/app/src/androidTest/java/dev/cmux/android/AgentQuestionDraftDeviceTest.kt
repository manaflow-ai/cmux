package dev.cmux.android

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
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
                questions = FeedSamples.questions, permissionId = "one", permissionFingerprint = "fingerprint")
            val owner = questionOwner("same-team", "same-mac", "same-session")
            val answers = mapOf("channel" to AgentAnswer(setOf("rc")),
                "notes" to AgentAnswer(setOf("transport", "feed"), "private free text"))
            AgentQuestionDraftStore(prefs).save(row, owner, 2, answers)
            assertTrue(prefs.all.isEmpty())
            val feed = AgentQuestionDraftStore(first)
            feed.save(row, owner, 2, answers)
            val stored = prefs.all.entries.single()
            for (text in listOf("fingerprint", "same-team", "same-session", "private free text", "transport")) {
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
