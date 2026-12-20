package dev.cmux.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** All that a restored route needs to check its owner. */
internal data class LaunchSession(val ownerId: String, val review: Boolean, val sessionId: String = "")

/**
 * A provider code may only be exchanged once. The process owns the exchange and its
 * result so locking, rotating or replacing an Activity only cancels that waiter.
 * No callback URI or code goes into an Intent saved for restoration or a Bundle.
 */
internal class IdentityCallbacks(private val scope: CoroutineScope) {
    private var pending: Deferred<Boolean>? = null
    private var generation = 0L

    @Synchronized
    fun start(exchange: suspend () -> Boolean) {
        val previous = pending
        pending = scope.async {
            // A duplicate must not replace a success with "already consumed".
            // An unrelated URI, however, must not suppress the real callback.
            previous?.await() == true || exchange()
        }
    }

    suspend fun await(): Boolean {
        val (attempt, result) = synchronized(this) { generation to (pending ?: return false) }
        val answer = runCatching { result.await() }
        currentCoroutineContext().ensureActive()
        return synchronized(this) {
            if (generation != attempt) return false
            if (pending === result) pending = null
            answer.getOrThrow()
        }
    }

    @Synchronized
    fun reset() {
        generation++
        pending?.cancel()
        pending = null
    }
}

private suspend fun revokeWithin(timeoutMs: Long, call: suspend () -> Unit) {
    try {
        withTimeoutOrNull(timeoutMs) { call() }
    } catch (_: Exception) {
        // A failed device call must not skip provider revocation. Never surface
        // provider diagnostics or restore a signed-out session after a failure.
        currentCoroutineContext().ensureActive()
    }
}

/** Complete local retirement even if removing the signed-in UI cancels the caller.
 * Device sign-out needs the old bearer before the provider invalidates it. */
internal suspend fun <T : Any> retireIdentity(
    scope: CoroutineScope,
    clear: suspend () -> T?,
    signOutDevice: suspend (T) -> Unit,
    revoke: suspend (T) -> Unit,
) = withContext(NonCancellable) {
    val removed = clear() ?: return@withContext
    scope.launch {
        revokeWithin(2_500) { signOutDevice(removed) }
        revokeWithin(3_000) { revoke(removed) }
    }
    Unit
}
