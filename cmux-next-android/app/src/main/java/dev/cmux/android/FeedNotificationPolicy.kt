package dev.cmux.android

import org.json.JSONObject
import java.security.MessageDigest

internal enum class NoticeLevel(val key: String, val title: String, val detail: String) {
    NEEDED("needed", "Only when I’m needed", "Questions and permission requests."),
    FINISHED("neededAndFinished", "Needed and finished", "Also finished tasks and Chief’s replies."),
    ALL("everything", "Everything", "Also errors and notifications from programs in your terminals.");

    companion object {
        fun saved(key: String?) = entries.firstOrNull { it.key == key } ?: FINISHED
    }
}

internal enum class NoticeKind(val title: String, val level: NoticeLevel, val category: String? = null) {
    PERMISSION("Your agent needs permission", NoticeLevel.NEEDED, "FEED_APPROVE"),
    QUESTION("Your agent has a question", NoticeLevel.NEEDED, "FEED_QUESTION"),
    INPUT("Terminal needs input", NoticeLevel.NEEDED),
    FINISHED("Your agent finished", NoticeLevel.FINISHED),
    CHIEF("Chief replied", NoticeLevel.FINISHED),
    FAILED("Your agent stopped with an error", NoticeLevel.ALL),
    TERMINAL("Terminal", NoticeLevel.ALL),
}

internal fun FeedPost.noticeKind(): NoticeKind? = when {
    // The host issues its own single signed feed-<id> push. A replayed
    // snapshot must never become a second alert or an empty session route.
    macRequest != null -> null
    acknowledged || row.resolved != null -> null
    needsInput -> NoticeKind.INPUT
    row.kind == AgentRowKind.PERMISSION -> NoticeKind.PERMISSION
    row.kind == AgentRowKind.QUESTION -> NoticeKind.QUESTION
    row.kind == AgentRowKind.FAILED -> NoticeKind.FAILED
    terminal && agentSession == null -> NoticeKind.TERMINAL
    row.kind == AgentRowKind.RESPONSE -> NoticeKind.FINISHED
    else -> null
}

/** No action carried by an intent grants permission to write. A banner only opens the
 * authenticated app on the live request. Its answer still goes through the shared reducer. */
internal fun noticeAction(kind: NoticeKind, categories: Map<String, Set<String>>): String? {
    val category = kind.category ?: return null
    val actions = categories[category] ?: return null
    return when {
        kind == NoticeKind.PERMISSION && "FEED_ALLOW" in actions -> "Review request"
        kind == NoticeKind.QUESTION && "FEED_REPLY" in actions -> "Answer in cmux"
        else -> null
    }
}

/** A notification action never carries an approval or reply. It only opens the
 * authenticated Feed reducer, which re-reads the pending request from the Mac
 * before allowing any decision. */
internal fun noticeActionDestination(notice: VerifiedNotice): Pair<String, String>? =
    if (notice.kind.category != null && !notice.terminalAgent && notice.target?.first != "feed" &&
        notice.event.matches(Regex("[A-Za-z0-9._:-]{1,512}"))) "feed" to notice.event else null

internal fun noticeCategories(
    call: (String, String) -> String = RustMobileApi::feedPush,
): Map<String, Set<String>> {
    val categories = JSONObject(call("categories", "{}")).getJSONArray("categories")
    return buildMap {
        for (i in 0 until categories.length()) {
            val category = categories.getJSONObject(i)
            val actions = category.getJSONArray("actions")
            put(category.getString("id"), buildSet {
                for (j in 0 until actions.length()) add(actions.getJSONObject(j).getString("id"))
            })
        }
    }
}

internal fun noticeTag(mac: String, id: String): String =
    "cmux.events." + PairProof.hex(MessageDigest.getInstance("SHA-256").digest(
        (mac.length.toString() + ":" + mac + id).toByteArray()
    ))

/** Two Macs may hold the same request id. Carry only the Mac-bound
 * notification tag in a request link, never the poster's URL or text. */
internal fun macFeedToken(mac: String, event: String): String =
    "feed-request-" + noticeTag(mac, event).substringAfterLast('.')

/** A delivered feed-<id> push retires only after its particular Mac has
 * supplied a whole open set on the current link, or the row was marked done. */
internal fun closedMacFeedBanners(
    team: String, snapshots: Map<String, MacFeedSnapshot>, done: Set<String>,
    delivered: List<Pair<String, String>>,
): List<String> {
    if (delivered.isEmpty()) return emptyList()
    val byOwner = snapshots.filterValues { it.team == team && it.live }.map { (mac, snapshot) ->
        noticeTag(mac, "feed-") to snapshot.requests.filterNot { it.itemId(mac) in done }
            .mapTo(mutableSetOf()) { noticeTag(mac, it.eventId) }
    }.toMap()
    return delivered.mapNotNull { (owner, tag) ->
        val open = byOwner[owner] ?: return@mapNotNull null
        tag.takeUnless { it in open }
    }
}

/** Never interpolate a program-controlled title into an approval banner, or show output
 * on the lock screen. Drop control characters and directional overrides from visible previews. */
internal fun noticeBody(text: String, previews: Boolean, locked: Boolean): String {
    val generic = "Open cmux to view this update."
    if (!previews || locked) return generic
    val cut = text.take(360).dropLastWhile(Char::isHighSurrogate)
    return cut.replace(Regex("[\\p{Cc}\\p{Cf}]+"), " ").trim().ifEmpty { generic }
}

/** The first snapshot is history. Reconnecting to the same Mac cannot replay a notification,
 * and loading an older page does not count as receiving a new event. */
internal class NoticeCursor(private val started: Long) {
    private val seen = linkedSetOf<String>()
    private var initial = true

    fun arrivals(posts: List<FeedPost>, now: Long): List<FeedPost> {
        val fresh = posts.filter { post ->
            seen.add(post.id) && !initial && !post.terminal &&
                post.createdAt in started..now && post.noticeKind() != null
        }
        initial = false
        while (seen.size > 2048) seen.remove(seen.first())
        return fresh
    }
}
