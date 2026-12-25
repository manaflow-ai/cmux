package dev.cmux.android

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.withContext
import uniffi.cmux_mobile_link_ffi.retryDelayMs

/** Recover a subscription on the same approved Mac. Only the read/subscription operation
 * is repeated. A caller's mutations are never replayed as part of a reconnect. */
internal suspend fun followLiveChannel(
    allowed: () -> Boolean = { true },
    onUnavailable: (Exception) -> Unit,
    waitForRetry: suspend (UInt) -> Unit = { delay(retryDelayMs(it).toLong()) },
    receive: suspend (ready: () -> Unit) -> Unit,
) {
    var failures = 0u
    while (allowed()) {
        currentCoroutineContext().ensureActive()
        try {
            receive { failures = 0u }
            // A normal EOF still needs a replacement subscription.
            if (!allowed()) return
            throw LiveError("closed")
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            currentCoroutineContext().ensureActive()
            onUnavailable(failure)
            if (!allowed()) return
            if (failure is IdentityError && failure.issue != IdentityIssue.OFFLINE) return
            if (failure is LinkFailure && (failure.unauthorized || failure.unpaired)) return
            if (failure is LiveError && failure.code in setOf("unpaired", "unauthorized", "forbidden")) return
            waitForRetry(++failures)
        }
    }
}

internal enum class LiveActivity { ACTIVE, AWAY, STOPPED }

/** Leaving the activity immediately stops its readers and writers. Keep only the underlying
 * authenticated transport dormant during a short app switch, then probe it before reuse.
 * Disposal, loss of connectivity, and revoking notification access skip this grace period. */
internal suspend fun followLiveLifecycle(
    activity: Flow<LiveActivity>,
    probe: suspend () -> Unit,
    disconnect: suspend () -> Unit,
    now: () -> Long = { SystemClock.elapsedRealtime() },
    wait: suspend (Long) -> Unit = { delay(it) },
    subscribe: suspend () -> Unit,
) {
    var leftAt: Long? = null
    var attached = false
    suspend fun forget() {
        if (attached) withContext(NonCancellable) {
            disconnect()
            attached = false
        }
        leftAt = null
    }
    try {
        activity.distinctUntilChanged().collectLatest { phase ->
            when (phase) {
                LiveActivity.ACTIVE -> {
                    val left = leftAt
                    if (left != null) {
                        // Timers can be delayed while Android suspends the process.
                        if (now() - left < SHORT_SUSPEND_MS) probe() else forget()
                        leftAt = null
                    }
                    attached = true
                    subscribe()
                }
                LiveActivity.AWAY -> if (attached) {
                    leftAt = now()
                    wait(SHORT_SUSPEND_MS)
                    forget()
                }
                LiveActivity.STOPPED -> forget()
            }
        }
    } finally {
        forget()
    }
}

// LinkMachine.shortSuspend on iOS.
private const val SHORT_SUSPEND_MS = 20_000L
