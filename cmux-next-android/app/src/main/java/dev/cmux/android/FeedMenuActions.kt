package dev.cmux.android

import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject

internal enum class FeedMenuAction(val tag: String) {
    READ("feed.markAllRead"), CLEAR("feed.clearAllNotifications"),
}

internal data class FeedMenuRequest(val action: FeedMenuAction, val team: String, val macs: Set<String>) {
    fun localReads(posts: List<FeedPost>, retry: Boolean): List<FeedPost> = when {
        action != FeedMenuAction.READ -> emptyList()
        retry -> posts.filter { it.sourceMac in macs }
        else -> posts
    }
}

/** A read is limited to the unread notifications the last tree showed at the tap.
 * Include Mac-only tab kinds. A blocked chat or a workspace's own unread bit
 * is not a notification. Do not collapse equally numbered surfaces across Macs. */
internal data class FeedTabMark(
    val mac: String, val surface: Long, val notification: Long, val createdAt: Long?,
    val registry: String?, val generation: String?, val workspace: String?, val tab: String?,
) {
    fun matches(current: FeedTabMark): Boolean {
        if (mac != current.mac || registry != current.registry || generation != current.generation ||
            surface != current.surface || workspace != current.workspace || tab != current.tab) return false
        return if (createdAt != null && current.createdAt != null) current.createdAt <= createdAt
            else current.notification == notification
    }
}

private fun JSONObject.feedNumber(key: String): Long? = when (val n = opt(key)) {
    is Long -> n.takeIf { it >= 0 }
    is Int -> n.toLong().takeIf { it >= 0 }
    else -> null
}

internal fun feedUnreadTabs(rows: List<JSONObject>, mac: String): Map<Long, FeedTabMark> {
    val result = sortedMapOf<Long, FeedTabMark>()
    val seen = hashSetOf<Long>()
    for (row in rows) {
        if (row.text("macId") != mac) continue
        val workspace = row.text("resource_id") ?: row.text("key") ?: row.feedNumber("id")?.toString()
        for (screen in row.workspaceEntries("screens")) {
            for (pane in screen.workspaceEntries("panes")) {
                for (tab in pane.workspaceEntries("tabs")) {
                    if (tab.optBoolean("dead") && tab.text("kind") != "pty") continue
                    val surface = tab.feedNumber("surface") ?: continue
                    if (!seen.add(surface)) {
                        result.remove(surface)
                        continue
                    }
                    val marker = tab.optJSONObject("notification") ?: continue
                    if (marker.opt("unread") != true) continue
                    val id = marker.feedNumber("notification") ?: continue
                    result[surface] = FeedTabMark(mac, surface, id, marker.feedNumber("created_at_ms"),
                        row.text("registry_id"), row.text("generation"), workspace, tab.text("tab_resource_id"))
                }
            }
        }
    }
    return result
}

/** Re-list on the connection that will issue the acks, including on retry.
 * Also observe newer subscription snapshots between writes. The daemon's
 * command accepts only a surface, so the check and write cannot be atomic. */
internal suspend fun acknowledgeFeedTabs(
    mac: String, atTap: Collection<FeedTabMark>, fresh: List<JSONObject>,
    stands: () -> Boolean, subscribed: () -> List<JSONObject> = { fresh },
    send: suspend (String, JSONObject) -> Unit,
) {
    val current = feedUnreadTabs(fresh, mac)
    var last: List<JSONObject>? = null
    var latest = current
    for (mark in atTap) {
        val snapshot = subscribed()
        if (snapshot !== last) {
            latest = if (snapshot === fresh) current else feedUnreadTabs(snapshot, mac)
            last = snapshot
        }
        if (latest[mark.surface]?.let(mark::matches) != true) continue
        val tab = current[mark.surface] ?: continue
        if (!mark.matches(tab)) continue
        currentCoroutineContext().ensureActive()
        if (!stands()) throw LiveError("unpaired")
        send("ack-tab-notifications", JSONObject().put("surface", mark.surface))
    }
}

/** A failed or reconnecting Mac cannot hold up another Mac's reads. Clear is
 * destructive and stops on first failure. Only Try Again starts another clear. */
internal suspend fun runFeedMenuRequest(
    request: FeedMenuRequest,
    send: suspend (String) -> Unit,
): Set<String> = coroutineScope {
    suspend fun attempt(mac: String): String? {
        currentCoroutineContext().ensureActive()
        return try {
            send(mac)
            null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            mac
        }
    }
    val targets = request.macs
    if (request.action == FeedMenuAction.READ) {
        targets.map { async { attempt(it) } }.awaitAll().filterNotNull().toSet()
    } else {
        val remaining = targets.toMutableSet()
        for (mac in targets) {
            if (attempt(mac) != null) break
            remaining.remove(mac)
        }
        remaining
    }
}

internal suspend fun LiveSession.updateFeedNotifications(
    request: FeedMenuRequest, snapshot: List<JSONObject>,
): Set<String> = withContext(Dispatchers.IO) {
    val owner = this@updateFeedNotifications
    runFeedMenuRequest(request) { mac ->
        fun linked() = owner.linkedForFeed(request.team, mac)
        fun connected() = linked() && owner.status.value[mac] == LiveStatus.CONNECTED
        if (!linked()) throw LiveError("unpaired")
        try {
            when (request.action) {
                FeedMenuAction.READ -> {
                    val marks = feedUnreadTabs(snapshot, mac).values
                    if (marks.isNotEmpty()) {
                        retryWorkspaceRead(false, { owner.ownsFeedMac(request.team, mac) }, untilAnswered = true) {
                            if (!connected()) throw LiveError("offline")
                            owner.withDaemon(mac) { daemon ->
                                val rows = daemonRows(daemon, mac)
                                acknowledgeFeedTabs(mac, marks, rows,
                                    stands = { owner.ownsFeedMac(request.team, mac) },
                                    subscribed = { owner.workspaces.value }) { method, params ->
                                    if (!connected()) throw LiveError("offline")
                                    daemon.request(method, params)
                                }
                            }
                        }
                    }
                }
                FeedMenuAction.CLEAR -> {
                    if (!connected()) throw LiveError("offline")
                    owner.withDaemon(mac) { daemon ->
                        currentCoroutineContext().ensureActive()
                        if (!connected()) throw LiveError("offline")
                        daemon.resource("notification.clear", idempotencyKey = "android-clear-${UUID.randomUUID()}")
                    }
                }
            }
        } finally {
            if (linked()) owner.relistWorkspaces(mac)
        }
    }
}
