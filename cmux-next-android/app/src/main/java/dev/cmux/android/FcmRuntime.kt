package dev.cmux.android

import android.content.Context
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions

/** Empty build values keep Firebase completely disabled in local and default builds. */
internal object FcmRuntime {
    val projectId: String get() = BuildConfig.FCM_PROJECT_ID.trim()
    val applicationId: String get() = BuildConfig.FCM_APPLICATION_ID.trim()
    val apiKey: String get() = BuildConfig.FCM_API_KEY.trim()
    val senderId: String get() = BuildConfig.FCM_SENDER_ID.trim()
    val enabled: Boolean get() = fcmBuildConfigured(projectId, applicationId, apiKey, senderId)

    fun app(context: Context): FirebaseApp? {
        if (!enabled) return null
        return runCatching {
            FirebaseApp.getApps(context).firstOrNull { it.name == FirebaseApp.DEFAULT_APP_NAME }
                ?: FirebaseApp.initializeApp(context, FirebaseOptions.Builder()
                    .setProjectId(projectId).setApplicationId(applicationId).setApiKey(apiKey)
                    .setGcmSenderId(senderId).build())
        }.getOrNull()
    }
}
