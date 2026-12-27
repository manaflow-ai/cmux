package dev.cmux.android

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import java.util.UUID

/**
 * Process-local, one-shot capabilities for notification decision buttons.
 *
 * The event and action are never accepted from a cmux URI or an exported
 * activity. A notification button carries only a random capability into the
 * private trampoline. Capabilities are deliberately lost on process death, so
 * a stale notification cannot affect a later signed-in account.
 */
internal data class FeedAnswerSpec(val index: Int)
internal data class FeedActionLaunch(
    val event: String, val action: FeedAction, val scope: String,
    val answer: FeedAnswerSpec? = null,
)

internal object FeedActionCapability {
    private const val TTL_MS = 10 * 60 * 1000L
    private const val MAX = 512
    private val token = Regex("[A-Za-z0-9._:-]{1,512}")
    private data class Entry(val launch: FeedActionLaunch, val expiresAt: Long)
    private val lock = Any()
    private val pending = linkedMapOf<String, Entry>()

    fun issue(event: String, action: FeedAction, scope: String, now: Long = System.currentTimeMillis()): String? {
        if (!event.matches(token)) return null
        val canonicalScope = canonicalScope(scope) ?: return null
        if (action !in setOf(FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW,
                FeedAction.DENY, FeedAction.ALWAYS_DENY)) return null
        val nonce = UUID.randomUUID().toString()
        synchronized(lock) {
            prune(now)
            while (pending.size >= MAX) {
                val oldest = pending.entries.iterator()
                if (!oldest.hasNext()) break
                oldest.next()
                oldest.remove()
            }
            pending[nonce] = Entry(FeedActionLaunch(event, action, canonicalScope), now + TTL_MS)
        }
        return nonce
    }

    fun issueAnswer(event: String, index: Int, scope: String, now: Long = System.currentTimeMillis()): String? {
        if (!event.matches(token) || index !in 0..3) return null
        val canonicalScope = canonicalScope(scope) ?: return null
        val nonce = UUID.randomUUID().toString()
        synchronized(lock) {
            prune(now)
            while (pending.size >= MAX) {
                val oldest = pending.entries.iterator()
                if (!oldest.hasNext()) break
                oldest.next()
                oldest.remove()
            }
            pending[nonce] = Entry(
                FeedActionLaunch(event, FeedAction.ANSWER, canonicalScope, FeedAnswerSpec(index)),
                now + TTL_MS,
            )
        }
        return nonce
    }

    fun consume(nonce: String?, expectedScope: String? = null,
        now: Long = System.currentTimeMillis()): FeedActionLaunch? {
        if (nonce.isNullOrEmpty()) return null
        synchronized(lock) {
            prune(now)
            val entry = pending.remove(nonce) ?: return null
            val canonicalExpected = expectedScope?.let(::canonicalScope)
            return entry.launch.takeIf { entry.expiresAt >= now &&
                (expectedScope == null || canonicalExpected != null && it.scope == canonicalExpected) }
        }
    }

    fun invalidateScope(scope: String) = synchronized(lock) {
        pending.entries.filter { it.value.launch.scope == scope }.forEach { pending.remove(it.key) }
    }

    fun invalidateTeam(team: String) = synchronized(lock) {
        pending.entries.filter { it.value.launch.scope.substringAfterLast('|') == team }.forEach { pending.remove(it.key) }
    }

    fun invalidateAll() = synchronized(lock) { pending.clear() }

    private fun prune(now: Long) {
        pending.entries.filter { it.value.expiresAt < now }.forEach { pending.remove(it.key) }
    }

    /** Canonical wire scope is exactly `account-id|session-id|team-id`, with no extra
     * fields or delimiters. This prevents a stale caller from broadening the
     * owner check with a prefix or suffix that happens to compare equal. */
    private fun canonicalScope(scope: String): String? {
        val fields = scope.split('|')
        if (fields.size != 3 || fields.any { !it.matches(token) }) return null
        return fields.joinToString("|")
    }
}

internal const val FEED_ACTION_CAPABILITY = "dev.cmux.android.feedActionCapability"
internal const val FEED_ACTION_FORWARD = "dev.cmux.android.feedActionForward"

/** Non-exported notification trampoline. It has no UI and forwards only a
 * second, process-local one-shot capability to MainActivity. */
class FeedActionActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        forward(intent)
        finish()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        forward(intent)
        finish()
    }

    private fun forward(input: Intent?) {
        val launch = FeedActionCapability.consume(input?.getStringExtra(FEED_ACTION_CAPABILITY))
        if (launch == null) {
            // Expired, replayed, or process-death actions degrade to a normal
            // Feed view. No action/event token survives this branch.
            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("cmux://feed/feed"), this, MainActivity::class.java))
            return
        }
        val nonce = (if (launch.answer != null) {
            FeedActionCapability.issueAnswer(launch.event, launch.answer.index, launch.scope)
        } else FeedActionCapability.issue(launch.event, launch.action, launch.scope)) ?: return
        startActivity(Intent(this, MainActivity::class.java).apply {
            action = FEED_ACTION_FORWARD
            putExtra(FEED_ACTION_CAPABILITY, nonce)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        })
    }
}
