package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** Only unanswered reads may cross a connection boundary. Never retry a
 * refusal, a stale daemon address, an unpaired Mac or a Mark Unread command. */
private fun unanswered(error: Exception): Boolean = when (error) {
    is LiveError -> error.code in setOf("closed", "offline", "reply_timeout")
    is LinkFailure -> !error.unauthorized && !error.unpaired && !error.unknownService
    is IdentityError -> error.issue == IdentityIssue.OFFLINE
    is IOException -> true
    else -> false
}

internal suspend fun retryWorkspaceRead(
    unread: Boolean,
    stands: () -> Boolean,
    pause: suspend (Long) -> Unit = { delay(it) },
    untilAnswered: Boolean = false,
    send: suspend (retry: Boolean) -> Unit,
) {
    // A menu read belongs to the linked Mac rather than a single workspace screen.
    // Wait out daemon restarts until a reply, a refusal or the owner's cancellation.
    val sticky = untilAnswered && !unread
    suspend fun attempt() {
        var spacing = 250L
        var retry = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            if (!stands()) return
            try {
                send(retry > 0)
                return
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (unread || !unanswered(e) || (!sticky && retry == 7)) throw e
                if (!stands()) return
                retry++
                pause(spacing)
                spacing = (spacing * 2).coerceAtMost(5_000L)
            }
        }
    }
    if (sticky) attempt()
    else withTimeoutOrNull(60_000L) { attempt() } ?: throw LiveError("reply_timeout")
}

/** Re-list on the connection that will issue the write, then again after
 * the write so a new notification cannot inherit an old surface's read. */
internal suspend fun sendWorkspaceRead(
    seen: WsItem,
    unread: Boolean,
    retry: Boolean,
    stands: () -> Boolean,
    list: suspend () -> List<WsItem>,
    request: suspend (String, JSONObject) -> Unit,
) {
    suspend fun current(): WsItem? {
        val matches = list().filter { it.id == seen.id && it.macId == seen.macId }
        if (matches.isEmpty()) return null
        return matches.singleOrNull()?.takeIf { it.sameDaemonRow(seen) }
            ?: throw LiveError("stale_workspace")
    }
    val row = current() ?: return
    if (!stands()) return
    // Send the first write even when a preceding Mark Unread hasn't reached
    // the Mac yet. A retry ends once the Mac has settled the old markers.
    if (retry && (!row.unread || workspaceAcknowledgments(seen, row).isEmpty())) return
    request("set-workspace-metadata", row.address().put("marked_unread", unread))
    if (unread || !stands()) return
    val after = current() ?: return
    for (surface in workspaceAcknowledgments(seen, after)) {
        if (!stands()) return
        try {
            request("ack-tab-notifications", JSONObject().put("surface", surface))
        } catch (error: LiveError) {
            // A closed tab does not prevent reading other tabs in this workspace.
            if (error.code !in setOf("not_found", "missing_surface", "surface_not_found")) throw error
        }
    }
}

private data class ReadKey(val live: LiveSession, val team: String, val mac: String, val workspace: String)
private class ReadTurn(val writing: Mutex)
private val pendingReads = mutableMapOf<ReadKey, ReadTurn>()

/** Each pending mark owns its caller's lifecycle. There is no background job,
 * disk queue, or persisted account state. A newer mark supersedes the older
 * one, and waits for any in-flight write on that workspace only. */
internal suspend fun markWorkspaceRead(live: LiveSession, seen: WsItem, unread: Boolean) {
    val team = live.teamId.value ?: throw LiveError("unpaired")
    val key = ReadKey(live, team, seen.macId, seen.id)
    val turn = synchronized(pendingReads) {
        ReadTurn(pendingReads[key]?.writing ?: Mutex()).also { pendingReads[key] = it }
    }
    fun stands() = synchronized(pendingReads) { pendingReads[key] === turn } &&
        live.teamId.value == team && live.macs.value.any { it.teamId == team && it.id == seen.macId }
    try {
        retryWorkspaceRead(unread, ::stands, untilAnswered = true) { retry ->
            turn.writing.withLock {
                if (!stands()) return@withLock
                live.withDaemon(seen.macId) { daemon ->
                    sendWorkspaceRead(seen, unread, retry, ::stands,
                        list = { listDaemonWorkspaces(daemon, seen.macId) },
                        request = { command, params -> daemon.request(command, params) })
                }
            }
        }
    } finally {
        synchronized(pendingReads) {
            if (pendingReads[key] === turn) pendingReads.remove(key)
        }
    }
}
