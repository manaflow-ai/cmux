package dev.cmux.android

import android.content.Context
import com.google.android.gms.tasks.Task
import com.google.firebase.messaging.FirebaseMessaging
import java.util.concurrent.CancellationException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

internal data class FcmPreferences(val kinds: List<String>, val mutedMacs: List<String>, val previews: Boolean)

/** FCM registration is opt-in and uses the same account/device route as APNs, in a separate row. */
internal class FcmPushRegistrationController(private val context: Context, private val identity: IdentityService) {
    private val vault get() = identity.vault

    // Token changes and edits from Settings can overlap, including across Activity
    // recreation. Serialize the provider writes, keeping sign-out independent.
    private companion object { val updates = Mutex() }

    suspend fun sync(preferences: FcmPreferences, rotatedToken: String? = null): Boolean =
        withContext(Dispatchers.IO) { updates.withLock { update(preferences, rotatedToken) } }

    private suspend fun update(preferences: FcmPreferences, rotatedToken: String?): Boolean {
        if (!FcmRuntime.enabled || !allowsFeedNotices(context)) return false
        val account = runCatching { identity.session() }.getOrNull() ?: return false
        if (account.optBoolean("demo") || !FcmActiveAccount(vault).permits(account)) return false
        val prefs = context.getSharedPreferences("cmux", Context.MODE_PRIVATE)
        if (!prefs.getBoolean("notifications.remote", false) || !prefs.getBoolean("notifications", true)) return false
        // The service persists rotated tokens before its callback returns. Reuse that
        // durable value on the next app launch, and only initialize Firebase when the
        // build is configured and the user has enabled closed-app alerts.
        val stored = (rotatedToken ?: FcmTokenStore.get(context))?.takeIf {
            it.length in 1..4096 && it.none(Char::isISOControl)
        }
        // Initialize the default app even when a token is cached. On normal launches
        // ask the SDK to reconcile a stale token after reinstall or rotation.
        val app = FcmRuntime.app(context) ?: return false
        if (app.options.projectId != FcmRuntime.projectId || app.options.applicationId != FcmRuntime.applicationId) return false
        val token = (rotatedToken ?: try {
            withTimeoutOrNull(5_000) { FirebaseMessaging.getInstance().token.awaitValue() }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } ?: stored)?.takeIf { it.length in 1..4096 && it.none(Char::isISOControl) } ?: return false
        val device = runCatching { identity.phoneId(account) }.getOrNull() ?: return false
        val body = JSONObject().put("token", token).put("projectId", FcmRuntime.projectId)
            .put("packageName", context.packageName).put("kinds", JSONArray(preferences.kinds.distinct()))
            .put("mutedMacs", JSONArray(preferences.mutedMacs.distinct().take(64))).put("previews", preferences.previews)
        return runCatching {
            identity.registerFcm(account, device, body)
            val state = JSONObject().put("user", account.getString("id"))
                .put("sessionId", account.getString("sessionId")).put("deviceId", device).put("token", token)
                // Token callbacks run outside Compose. Persist the complete server policy so a
                // rotated token cannot silently re-enable muted Macs or change preview policy.
                .put("kinds", JSONArray(preferences.kinds.distinct()))
                .put("mutedMacs", JSONArray(preferences.mutedMacs.distinct().take(64)))
                .put("previews", preferences.previews)
            identity.storeFcmState(account, state)
            true
        }.getOrElse {
            // If sign-out won between provider registration and the owner-checked
            // local commit, retire the just-created server row with the old bearer.
            runCatching { identity.deleteFcm(account, device) }
            false
        }
    }

    /** Settings and token callbacks share this encrypted policy snapshot. */
    fun savedPreferences(): FcmPreferences? = runCatching {
        val state = vault.get(FcmState.RECORD) ?: return null
        fun strings(key: String) = state.optJSONArray(key)?.let { array ->
            (0 until array.length()).mapNotNull { array.optString(it).takeIf(String::isNotBlank) }
        } ?: emptyList()
        FcmPreferences(strings("kinds"), strings("mutedMacs"), state.optBoolean("previews", false))
    }.getOrNull()

    /** Called before local account retirement. It has the old bearer and device id. */
    suspend fun unregister() = withContext(Dispatchers.IO) { updates.withLock { remove() } }

    private suspend fun remove() {
        val state = runCatching { vault.get(FcmState.RECORD) }.getOrNull() ?: return
        val account = runCatching { identity.session() }.getOrNull()
        if (account == null || state.text("user") != account.text("id") || state.text("sessionId") != account.text("sessionId")) {
            vault.put(FcmState.RECORD, null)
            return
        }
        runCatching { identity.deleteFcm(account, state.getString("deviceId")) }
        vault.put(FcmState.RECORD, null)
    }

    private object FcmState { const val RECORD = "push.fcm" }
}

private suspend fun <T> Task<T>.awaitValue(): T = suspendCancellableCoroutine { continuation ->
    addOnCompleteListener { result ->
        if (result.isCanceled) continuation.cancel(CancellationException("FCM task cancelled"))
        else if (result.isSuccessful) continuation.resume(result.result)
        else continuation.resumeWithException(result.exception ?: IllegalStateException("FCM task failed"))
    }
}
