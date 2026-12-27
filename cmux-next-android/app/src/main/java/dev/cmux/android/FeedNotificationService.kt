package dev.cmux.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.combine

private const val CHANNEL = "cmux.live-notices"
private const val NOTICE_ID = 2
private const val START = "dev.cmux.android.START_NOTICES"
private const val STOP = "dev.cmux.android.STOP_NOTICES"

internal data class NoticeTarget(val team: String, val mac: String) {
    fun matches(teamId: String?, macId: String?, status: Map<String, LiveStatus>) =
        teamId == team && macId == mac && status[mac] == LiveStatus.CONNECTED
}

private fun permitsService(context: Context, prefs: SharedPreferences, mac: String): Boolean {
    val manager = context.getSystemService(NotificationManager::class.java) ?: return false
    return !prefs.getBoolean("lock", false) && prefs.getBoolean("notifications", true) &&
        prefs.getBoolean(noticeMacKey(mac), true) && allowsFeedNotices(context) &&
        manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
}

/** This grant exists only in memory. Service intents can identify a pending request but
 * cannot create one, switch teams, reconnect a link or opt in on the user's behalf. */
private class NoticeGrant(
    val session: LiveSession,
    val target: NoticeTarget,
    val prefs: SharedPreferences,
) {
    val token: Uri = Uri.fromParts("cmux-notices", UUID.randomUUID().toString(), null)
    var running by mutableStateOf(false)

    fun valid(context: Context) = target.matches(session.teamId.value, session.macId.value, session.status.value) &&
        permitsService(context, prefs, target.mac)
}

// Android service callbacks and settings actions both run on the main thread.
private var grant by mutableStateOf<NoticeGrant?>(null)

internal fun retainingNotifications(session: LiveSession) =
    grant?.let { it.session === session && it.running } == true

internal fun requestedNotifications(session: LiveSession) = grant?.session === session

internal fun startFeedNotificationService(
    context: Context, lifecycle: Lifecycle?, session: LiveSession, prefs: SharedPreferences, target: NoticeTarget,
): Boolean {
    if (grant != null || lifecycle?.currentState != Lifecycle.State.RESUMED) return false
    val request = NoticeGrant(session, target, prefs)
    if (!request.valid(context)) return false
    grant = request
    val intent = Intent(context, FeedNotificationService::class.java).setAction(START).setData(request.token)
    try {
        if (context.startForegroundService(intent) != null) return true
    } catch (_: RuntimeException) {
        // The OS can reject the request if the app went into the background during the tap.
    }
    grant = null
    return false
}

internal fun stopFeedNotificationService(context: Context, session: LiveSession? = null) {
    val current = grant ?: return
    if (session != null && current.session !== session) return
    grant = null
    context.stopService(Intent(context, FeedNotificationService::class.java))
}

/** Keep only the existing authenticated daemon subscription. The LiveProvider owns it
 * and observes retainingNotifications() even while the activity is stopped. */
class FeedNotificationService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var active: NoticeGrant? = null
    private var watching: Job? = null
    private val permissions = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            active?.let { if (!it.valid(context)) end() }
        }
    }

    override fun onBind(intent: Intent?) = null

    override fun onCreate() {
        super.onCreate()
        val filter = IntentFilter().apply {
            addAction(NotificationManager.ACTION_APP_BLOCK_STATE_CHANGED)
            addAction(NotificationManager.ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(permissions, filter, RECEIVER_NOT_EXPORTED)
        else registerReceiver(permissions, filter)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val requested = grant
        if (requested == null) {
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        // A delayed action from a dismissed banner cannot stop a later opt-in.
        if (intent == null || intent.data != requested.token) return START_NOT_STICKY
        if (intent.action == STOP || !requested.valid(this)) {
            grant = null
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        if (intent.action != START || active === requested) return START_NOT_STICKY
        active = requested
        try {
            startForeground(NOTICE_ID, ongoing(requested))
        } catch (_: RuntimeException) {
            end()
            return START_NOT_STICKY
        }
        requested.running = true
        watching?.cancel()
        watching = scope.launch {
            val live = requested.session
            combine(live.teamId, live.macId, live.status) { team, mac, status ->
                requested.target.matches(team, mac, status)
            }.collect { matches ->
                if (active === requested && (!matches || !requested.valid(this@FeedNotificationService))) end()
            }
        }
        return START_NOT_STICKY
    }

    private fun ongoing(request: NoticeGrant): Notification {
        val manager = checkNotNull(getSystemService(NotificationManager::class.java))
        manager.createNotificationChannel(NotificationChannel(
            CHANNEL, "Background connection", NotificationManager.IMPORTANCE_LOW,
        ))
        val stop = PendingIntent.getService(this, 0,
            Intent(this, FeedNotificationService::class.java).setAction(STOP).setData(request.token),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val action = Notification.Action.Builder(Icon.createWithResource(this, R.drawable.ic_cmux), "Stop", stop)
        val builder = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_cmux).setContentTitle("cmux is connected")
            .setContentText("Receiving messages from your Mac.")
            .setOnlyAlertOnce(true).setLocalOnly(true).setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE).setVisibility(Notification.VISIBILITY_PUBLIC)
            .setDeleteIntent(stop).addAction(action.build())
        if (Build.VERSION.SDK_INT >= 31) builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        return builder.build()
    }

    private fun end() {
        if (grant === active) grant = null
        stopSelf()
    }

    override fun onDestroy() {
        if (grant === active) grant = null
        scope.cancel()
        unregisterReceiver(permissions)
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
