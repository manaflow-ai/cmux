package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityLifecycleTest {
    private fun checkLifecycle(test: suspend CoroutineScope.(CoroutineScope) -> Unit) = runBlocking {
        val process = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            withTimeout(5_000) { test(process) }
        } finally {
            process.cancel()
        }
    }

    @Test fun lockCancelsOnlyTheWaiterAndDuplicateDeliveryExchangesOnce() = checkLifecycle { process ->
        val callbacks = IdentityCallbacks(process)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var exchanges = 0
        callbacks.start {
            exchanges++
            entered.complete(Unit)
            release.await()
            true
        }
        val activity = launch(start = CoroutineStart.UNDISPATCHED) { callbacks.await() }
        entered.await()
        activity.cancelAndJoin()
        callbacks.start {
            exchanges++
            false
        }
        release.complete(Unit)
        assertTrue(callbacks.await())
        assertEquals(1, exchanges)
        assertFalse(callbacks.await())
    }

    @Test fun unrelatedUriDoesNotConsumeAMatchingReturn() = checkLifecycle { process ->
        val callbacks = IdentityCallbacks(process)
        callbacks.start { false }
        callbacks.start { true }
        assertTrue(callbacks.await())
        assertFalse(callbacks.await())
    }

    @Test fun failureIsDeliveredOnceAfterTheActivityIsReplaced() = checkLifecycle { process ->
        val callbacks = IdentityCallbacks(process)
        val release = CompletableDeferred<Unit>()
        callbacks.start {
            release.await()
            throw IdentityError("Sign in again.")
        }
        val activity = launch(start = CoroutineStart.UNDISPATCHED) { callbacks.await() }
        activity.cancelAndJoin()
        release.complete(Unit)
        val failure = runCatching { callbacks.await() }.exceptionOrNull()
        assertTrue(failure is IdentityError)
        assertEquals("Sign in again.", failure?.message)
        assertFalse(callbacks.await())
    }

    @Test fun signOutInvalidatesThePreviousResultWithoutCancellingTheNewWaiter() = checkLifecycle { process ->
        val callbacks = IdentityCallbacks(process)
        val pending = CompletableDeferred<Boolean>()
        callbacks.start { pending.await() }
        val previous = async(start = CoroutineStart.UNDISPATCHED) { callbacks.await() }
        callbacks.reset()
        callbacks.start { true }
        assertFalse(previous.await())
        assertTrue(callbacks.await())
    }

    @Test fun signOutReturnsBeforeNetworkAndStillRevokesAfterDeviceFailure() = checkLifecycle { process ->
        val offline = CompletableDeferred<Unit>()
        val revoked = CompletableDeferred<String>()
        var local: String? = "old"
        retireIdentity(
            process,
            clear = { local.also { local = null } },
            signOutDevice = {
                offline.await()
                throw IOException()
            },
            revoke = { revoked.complete(it) },
        )
        assertNull(local)
        assertFalse(revoked.isCompleted)
        local = "new"
        offline.complete(Unit)
        assertEquals("old", revoked.await())
        assertEquals("new", local)
    }

    @Test fun timedOutDeviceCleanupStillRevokesTheRemovedSession() = checkLifecycle { process ->
        val revoked = CompletableDeferred<String>()
        retireIdentity(
            process,
            clear = { "old" },
            signOutDevice = { withTimeout(1) { awaitCancellation() } },
            revoke = { revoked.complete(it) },
        )
        assertEquals("old", revoked.await())
    }

    @Test fun disposingSignedInUiCannotInterruptLocalCleanupOrRemoteRevocation() = checkLifecycle { process ->
        val resume = CompletableDeferred<Unit>()
        val actions = mutableListOf<String>()
        val done = CompletableDeferred<Unit>()
        val activity = launch(start = CoroutineStart.UNDISPATCHED) {
            retireIdentity(
                process,
                clear = {
                    actions.add("vault")
                    resume.await()
                    actions.add("previews")
                    "old"
                },
                signOutDevice = { actions.add("device") },
                revoke = {
                    actions.add("revoke")
                    done.complete(Unit)
                },
            )
        }
        activity.cancel()
        resume.complete(Unit)
        activity.join()
        done.await()
        assertEquals(listOf("vault", "previews", "device", "revoke"), actions)
    }
}
