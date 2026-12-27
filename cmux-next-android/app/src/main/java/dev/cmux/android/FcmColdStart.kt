package dev.cmux.android

import android.content.Context
import android.app.ActivityManager
import androidx.core.os.UserManagerCompat
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/** Cold-start path. It only reveals a sealed, fresh event for the active account. */
internal class FcmColdStartReceiver(private val context: Context) {
    private val identity = IdentityService(context.applicationContext)

    suspend fun receive(data: Map<String, String>): Boolean {
        if (!FcmRuntime.enabled || !UserManagerCompat.isUserUnlocked(context)) return false
        // The live collector owns foreground banners. FCM is only the closed-app
        // fallback, so a provider callback must never duplicate an in-app notice.
        val manager = context.getSystemService(ActivityManager::class.java)
        if (manager?.runningAppProcesses?.any {
                it.processName == context.packageName &&
                    it.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE
            } == true) return false
        // A late callback may arrive after the user disables closed-app alerts. The
        // server registration is removed by the settings effect, and this local gate
        // makes that removal fail closed even while an old delivery is in flight.
        val prefs = context.getSharedPreferences("cmux", Context.MODE_PRIVATE)
        if (!prefs.getBoolean("notifications.remote", false)) return false
        val payload = FcmNoticePayload.decode(data) ?: return false
        val account = identity.cachedSession() ?: return false
        if (!FcmActiveAccount(identity.vault).permits(account)) return false
        val notice = try {
            val phone = identity.phoneId(account)
            val trust = IdentityProof(context, account.getString("id"), phone, payload.mac).notificationTrust()
                ?: return false
            trust.open(payload.userInfo)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        } ?: return false
        val now = System.currentTimeMillis() / 1000
        return identity.deliverFcm(account, notice, now)
    }
}

/** Preserve the platform's private body and level/mute/lock policy. */
internal fun postVerifiedColdStart(context: Context, prefs: android.content.SharedPreferences, notice: VerifiedNotice) {
    val route = notice.target ?: return
    // Cold-start opens are deliberately view-only. Approval and reply actions require
    // the live authenticated link and are never exposed from an FCM callback.
    postNotice(context, prefs, notice.mac, notice.event, notice.kind,
        if (notice.previews) notice.body else "", route.first, route.second, actions = false)
}
