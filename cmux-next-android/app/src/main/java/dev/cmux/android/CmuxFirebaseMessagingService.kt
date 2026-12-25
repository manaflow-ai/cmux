package dev.cmux.android

import com.google.firebase.messaging.FirebaseMessagingService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Explicitly disabled when the build has no Firebase values. No payload is logged. */
internal class CmuxFirebaseMessagingService : FirebaseMessagingService() {
    companion object { private const val CALLBACK_TIMEOUT_MS = 8_000L }

    /** Firebase may stop this service after the callback returns. Keep the bounded work
     * inside the callback and move blocking identity/crypto operations off the main thread. */
    private fun runCallback(block: suspend () -> Unit) {
        try {
            runBlocking {
                withTimeoutOrNull(CALLBACK_TIMEOUT_MS) { withContext(Dispatchers.IO) { block() } }
            }
        } catch (_: Exception) {
            // The key store can be locked or unavailable during a cold start.
            // Never log a payload or post an unverified fallback.
        }
    }

    override fun onNewToken(token: String) {
        if (!FcmRuntime.enabled) return
        // Keep vault/SharedPreferences work inside the same bounded callback lifetime as
        // network registration. Firebase can stop this service as soon as this method returns.
        runCallback {
            FcmTokenStore.save(applicationContext, token)
            val prefs = getSharedPreferences("cmux", MODE_PRIVATE)
            if (!prefs.getBoolean("notifications.remote", false)) return@runCallback
            val identity = IdentityService(applicationContext)
            val controller = FcmPushRegistrationController(applicationContext, identity)
            // Reuse the last server policy. Reconstructing only from the level would drop
            // per-Mac mutes every time Firebase rotates a token.
            val options = controller.savedPreferences() ?: run {
                val level = NoticeLevel.saved(prefs.getString(NOTICE_LEVEL, null))
                FcmPreferences(level.fcmKinds(), fcmMutedMacIds(prefs.all), prefs.getBoolean(NOTICE_PREVIEWS, false))
            }
            controller.sync(options, token)
        }
    }

    override fun onMessageReceived(message: com.google.firebase.messaging.RemoteMessage) {
        if (!FcmRuntime.enabled || message.data.isEmpty()) return
        runCallback { FcmColdStartReceiver(applicationContext).receive(message.data) }
    }
}
