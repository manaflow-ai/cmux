package dev.cmux.android

import java.util.WeakHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** A request owned by the Mac application (a held PR, sign-in, or consent).
 * The paired host supplies the entire open set in each channel message. */
internal data class MacFeedRequest(
    val id: String,
    val title: String,
    val body: String,
    val kind: String,
    val source: String,
    val url: String?,
    val createdAt: Long,
) {
    fun itemId(mac: String) = "macreq-$mac-$id"
    val eventId get() = "feed-$id"
    val linkLabel get() = body.ifEmpty { url.orEmpty() }

    // Match MacNeedsYouFeed.swift's Markdown for Copy and Share. The card
    // itself paints the two text fields literally, with only the host URL active.
    fun markdown() = buildString {
        append("**").append(escaped(title)).append("**")
        if (url != null) append("\n\n[").append(escaped(linkLabel)).append("](<").append(url).append(">)")
        else if (body.isNotEmpty()) append("\n\n").append(escaped(body))
    }

    fun post(mac: String, name: String): FeedPost {
        val key = itemId(mac)
        return FeedPost(
            key, name, "", "", source.ifEmpty { "cmux" },
            AgentRow(key, AgentRowKind.NOTICE, markdown()), createdAt,
            needsInput = true, route = "feed", sourceMac = mac, macRequest = this,
        )
    }

    companion object {
        private val newlines = Regex("\r\n|[\r\n\u000B\u000C\u0085\u2028\u2029]")
        private fun singleLine(value: String) = value.replace(newlines, " ")
        private fun escaped(text: String) = buildString {
            for (c in text) {
                if (c in "\\`*_{}[]()<>#+-.!|~") append('\\')
                append(c)
            }
        }

        /** A malformed envelope is not a report of zero requests. Only a
         * well-formed array can remove an existing set, including an empty one. */
        fun parse(bytes: ByteArray): List<MacFeedRequest>? {
            val rows = try {
                JSONObject(bytes.decodeToString(throwOnInvalidSequence = true)).optJSONArray("items")
            } catch (_: Exception) {
                null
            } ?: return null
            val requests = linkedMapOf<String, MacFeedRequest>()
            for (i in 0 until rows.length()) {
                val row = rows.optJSONObject(i) ?: return null
                val id = row.text("id") ?: continue
                val title = row.text("title") ?: continue
                val url = row.text("url")?.takeIf { it.startsWith("https://") && agentLinkAllowed(it) }
                val time = when (val raw = row.opt("created_at_ms")) {
                    is Int -> raw.toLong()
                    is Long -> raw
                    else -> 0L
                }
                requests[id] = MacFeedRequest(id, singleLine(title), singleLine(row.text("body").orEmpty()),
                    row.text("kind").orEmpty(), singleLine(row.text("source").orEmpty()), url, time)
            }
            return requests.values.toList()
        }
    }
}

internal data class MacFeedSnapshot(val team: String, val requests: List<MacFeedRequest>, val live: Boolean)

/** One reader per authenticated Mac link. Disconnect preserves the last rows
 * but revokes this snapshot's authority to dismiss delivered notifications. */
internal class MacNeedsYouFeed {
    private val open = MutableStateFlow<Map<String, MacFeedSnapshot>>(emptyMap())
    val snapshots = open.asStateFlow()
    val enabledTeam = MutableStateFlow<String?>(null)
    private val owners = mutableMapOf<String, Any>()
    private val unsupported = WeakHashMap<MacLink, Boolean>()

    @Synchronized
    fun retain(macs: Set<String>) {
        owners.keys.retainAll(macs)
        open.value = open.value.filterKeys { it in macs }
    }

    @Synchronized
    private fun publish(mac: String, owner: Any, snapshot: MacFeedSnapshot): Boolean {
        if (owners[mac] !== owner) return false
        open.value = open.value + (mac to snapshot)
        return true
    }

    internal suspend fun consume(
        team: String, mac: String, current: () -> Boolean = { true }, receive: suspend () -> ByteArray?,
    ) {
        val owner = Any()
        synchronized(this) {
            if (!current()) return
            owners[mac] = owner
            val prior = open.value[mac]
            if (prior != null) open.value = if (prior.team == team) open.value + (mac to prior.copy(live = false))
                else open.value - mac
        }
        try {
            while (current()) {
                val bytes = receive() ?: break
                currentCoroutineContext().ensureActive()
                val next = MacFeedRequest.parse(bytes) ?: continue
                if (!current() || !publish(mac, owner, MacFeedSnapshot(team, next, live = true))) break
            }
        } finally {
            synchronized(this) {
                if (owners[mac] === owner) {
                    owners.remove(mac)
                    open.value[mac]?.let { open.value = open.value + (mac to it.copy(live = false)) }
                }
            }
        }
    }

    suspend fun read(session: LiveSession, mac: String) {
        enabledTeam.collectLatest { team ->
            if (team == null || !session.linkedForFeed(team, mac)) return@collectLatest
            try {
                val link = session.link(mac)
                if (synchronized(unsupported) { unsupported.containsKey(link) }) return@collectLatest
                try {
                    val channel = session.channel("needs-you", macId = mac)
                    try {
                        consume(team, mac, current = {
                            !link.isClosed && enabledTeam.value == team && session.linkedForFeed(team, mac)
                        }, receive = channel::recv)
                    } finally {
                        withContext(NonCancellable) { runCatching { channel.close() } }
                    }
                } catch (failure: LinkFailure) {
                    // Older Macs refuse the service. Do not reopen it on this link.
                    if (failure.unknownService) synchronized(unsupported) { unsupported[link] = true }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Optional service. Keep the agent and terminal subscriptions alive.
                currentCoroutineContext().ensureActive()
            }
        }
    }
}
