package dev.cmux.android

import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/** Never include arguments, paths or text returned by the Mac in the notice. */
internal class WorkspaceCreationFailure(
    val retryKey: String?,
    reason: String,
) : IOException("Couldn’t create a workspace. $reason")

private fun workspaceFailureCode(error: Exception): String = when (error) {
    is LiveError -> error.code
    is LinkFailure -> when {
        error.unauthorized -> "unauthorized"
        error.unpaired -> "unpaired"
        error.unknownService -> "unknown_service"
        else -> "closed"
    }
    is IdentityError -> "unauthorized"
    is IOException -> "closed"
    else -> "refused"
}

private val transientCreateErrors = setOf("busy", "registry_busy", "reply_timeout", "offline", "closed")

internal fun workspaceCreationFailure(code: String, key: String?): WorkspaceCreationFailure {
    val retry = key?.takeIf { code in transientCreateErrors }
    val reason = when (code) {
        "offline" -> "The Mac is offline. Reconnect to it first."
        "busy", "registry_busy" -> "The Mac was busy. Try again in a moment."
        "reply_timeout", "closed" -> if (retry != null) "The connection to the Mac dropped before it answered."
            else "The Mac didn’t answer. Check the list before creating another workspace."
        "unpaired" -> "Pair with this Mac first."
        "unauthorized" -> "Sign in again to connect to the Mac."
        "unknown_service", "unknown_command", "unsupported" -> "Update cmux on the Mac to use this feature."
        "forbidden", "permission_denied", "untrusted" -> "The Mac denied access. Check its permissions."
        "invalid_directory", "invalid_folder", "unsafe_directory" -> "Choose a folder that the Mac can open."
        "invalid_reply" -> "The Mac sent an unreadable response. Refresh the workspace list."
        else -> "The Mac declined this request. Check cmux on the Mac."
    }
    return WorkspaceCreationFailure(retry, reason)
}

/** Only a ledger-backed pair of commands can be replayed on a fresh link. A
 * terminal's new-workspace and its subsequent shell input are never replayed. */
internal suspend fun createWithRecovery(
    keyed: Boolean,
    previous: String? = null,
    waitForLink: suspend (Int) -> Unit = { delay(500L shl it.coerceAtMost(3)) },
    send: suspend (String) -> WsItem,
): WsItem {
    val key = previous ?: UUID.randomUUID().toString()
    val replayKey = key.takeIf { keyed }
    var reason = "reply_timeout"
    val workspace = withTimeoutOrNull(60_000L) {
        for (attempt in 0..15) {
            if (attempt > 0) waitForLink(attempt - 1)
            try {
                return@withTimeoutOrNull send(key)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                reason = workspaceFailureCode(error)
                if (replayKey == null || reason !in transientCreateErrors) break
            }
        }
        null
    }
    return workspace ?: throw workspaceCreationFailure(reason, replayKey)
}
