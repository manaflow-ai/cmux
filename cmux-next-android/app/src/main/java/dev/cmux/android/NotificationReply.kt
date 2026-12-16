package dev.cmux.android

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import java.lang.ref.WeakReference
import java.util.UUID
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val REMOTE_TEXT = "dev.cmux.android.REPLY_TEXT"
private const val DRAFT = "dev.cmux.android.DRAFT_REPLY"
private const val WINDOW = 15 * 60_000L

internal fun noticeReplyText(value: CharSequence?): String? {
    if (value == null || value.length > 4096) return null
    val text = value.toString().trim()
    if (text.isEmpty() || text.any { it.isISOControl() && it != '\n' && it != '\t' }) return null
    return try {
        text.takeIf { it.encodeToByteArray(throwOnInvalidSequence = true).size <= 4096 }
    } catch (_: Exception) {
        null
    }
}

internal fun noticeReplyMatches(
    issuedAt: Long, now: Long, expectedTitle: String, expectedBody: String, title: String?, body: String?,
): Boolean = issuedAt >= 0 && now >= issuedAt && now - issuedAt <= WINDOW &&
    expectedTitle == title && expectedBody == body

/** A native RemoteInput requires a mutable PendingIntent. It can supply only a draft,
 * never a recipient, an authenticated identity, a permission decision or a send.
 * Keep capabilities in this process, never in intents or restored instance state. */
internal class ChiefNoticeSource(val session: ChiefSession, val live: LiveSession, val message: String)

private class NoticeOwner(
    val live: LiveSession, val identity: IdentityService, val prefs: SharedPreferences,
)

private class ReplyOffer(
    val owner: NoticeOwner, session: ChiefSession, val mac: String, val team: String,
    val thread: String, val message: String, val tag: String, val id: Int, val body: String,
    val issued: Long = SystemClock.elapsedRealtime(),
) {
    private val source = WeakReference(session)
    fun current(context: Context): ChiefSession? {
        val chat = source.get() ?: return null
        val prefs = owner.prefs
        val now = SystemClock.elapsedRealtime()
        if (owner !== currentOwner || now < issued || now - issued > WINDOW ||
            owner.identity.sessionExpired.value || !owner.identity.isPaired(mac) ||
            !NoticeTarget(team, mac).matches(owner.live.teamId.value, owner.live.macId.value, owner.live.status.value) ||
            chat.demo || chat.macId != mac || chat.conversationId != thread || !chat.canSend || !chat.agreed ||
            prefs.getBoolean("lock", false) || !prefs.getBoolean("notifications", true) ||
            !prefs.getBoolean(noticeMacKey(mac), true) || prefs.getBoolean(chat.muteKey, false) ||
            !allowsFeedNotices(context) ||
            context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked != false
        ) return null
        // A newer message or a retraction supersedes the question on the banner.
        val row = chat.rows.lastOrNull() ?: return null
        return chat.takeIf {
            row.id == message && !row.mine && !row.retracted &&
                noticeBody(row.body, prefs.getBoolean(NOTICE_PREVIEWS, false), false) == body
        }
    }
}

private class ReplyDraft(val offer: ReplyOffer, val text: String)

private var currentOwner: NoticeOwner? = null
private val offers = linkedMapOf<Uri, ReplyOffer>()
private var pending by mutableStateOf<ReplyDraft?>(null)

internal fun clearNoticeReplies() {
    offers.clear()
    pending = null
}

internal fun chiefReplyAction(
    context: Context, source: ChiefNoticeSource, mac: String, thread: String, tag: String, id: Int, body: String,
): Notification.Action? {
    // Authentication-required actions and protected confirmation are both required.
    if (Build.VERSION.SDK_INT < 31) return null
    val owner = currentOwner ?: return null
    if (owner.live !== source.live) return null
    val team = owner.live.teamId.value ?: return null
    val offer = ReplyOffer(owner, source.session, mac, team, thread, source.message, tag, id, body)
    if (offer.current(context) == null) return null
    val uri = Uri.fromParts("cmux-reply", UUID.randomUUID().toString(), null)
    offers.entries.removeAll { it.value.tag == tag || offer.issued - it.value.issued > WINDOW }
    while (offers.size >= 32) offers.remove(offers.keys.first())
    offers[uri] = offer
    val intent = Intent(context, NotificationReplyReceiver::class.java).setAction(DRAFT).setData(uri)
    val reply = PendingIntent.getBroadcast(context, 0, intent,
        PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_MUTABLE)
    return Notification.Action.Builder(Icon.createWithResource(context, R.drawable.ic_cmux), "Reply", reply)
        .setAuthenticationRequired(true)
        .setSemanticAction(Notification.Action.SEMANTIC_ACTION_REPLY)
        .setAllowGeneratedReplies(false)
        .addRemoteInput(RemoteInput.Builder(REMOTE_TEXT).setLabel("Reply to Chief").build()).build()
}

class NotificationReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != DRAFT || pending != null) return
        val offer = offers.remove(intent.data ?: return) ?: return
        if (offer.current(context) == null) return
        val text = try {
            noticeReplyText(RemoteInput.getResultsFromIntent(intent)?.getCharSequence(REMOTE_TEXT))
        } catch (_: RuntimeException) {
            null
        } ?: return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        try {
            val banner = manager.activeNotifications.firstOrNull { it.tag == offer.tag && it.id == offer.id }
                ?.notification ?: return
            val title = banner.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
            val body = banner.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
            if (!noticeReplyMatches(offer.issued, SystemClock.elapsedRealtime(), NoticeKind.CHIEF.title,
                    offer.body, title, body)) return
            val tap = banner.contentIntent ?: return
            val review = Notification.Builder(context, banner.channelId)
                .setSmallIcon(R.drawable.ic_cmux).setContentTitle("Reply to Chief")
                .setContentText("Open cmux to review and send your reply.")
                .setVisibility(Notification.VISIBILITY_SECRET).setContentIntent(tap).setAutoCancel(true)
                .setLocalOnly(true).setOnlyAlertOnce(true)
                .setTimeoutAfter((WINDOW - (SystemClock.elapsedRealtime() - offer.issued)).coerceAtLeast(1))
                .build()
            manager.notify(offer.tag, offer.id, review)
            pending = ReplyDraft(offer, text)
        } catch (_: SecurityException) {
            // Permission may have been revoked during the system reply UI.
        }
    }
}

@Composable
internal fun NotificationReplyHost(
    context: Context, prefs: SharedPreferences, identity: IdentityService, live: LiveSession, lifecycle: Lifecycle,
) {
    val owner = remember(live, prefs, identity) { NoticeOwner(live, identity, prefs) }
    var resumed by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) }
    DisposableEffect(owner, lifecycle) {
        clearNoticeReplies()
        currentOwner = owner
        val observer = LifecycleEventObserver { _, _ ->
            resumed = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            if (currentOwner === owner) {
                clearNoticeReplies()
                currentOwner = null
            }
        }
    }
    val draft = pending ?: return
    val offer = draft.offer
    fun discard() {
        if (pending !== draft) return
        pending = null
        context.getSystemService(NotificationManager::class.java)?.cancel(offer.tag, offer.id)
    }
    LaunchedEffect(draft) {
        delay((WINDOW - (SystemClock.elapsedRealtime() - offer.issued)).coerceAtLeast(0))
        discard()
    }
    if (!resumed) return
    if (owner !== offer.owner || offer.current(context) == null) {
        SideEffect { discard() }
        return
    }
    val scope = rememberCoroutineScope()
    var sending by remember(draft) { mutableStateOf(false) }
    var failed by remember(draft) { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = ::discard,
        title = { Text("Send this reply to Chief?") },
        text = {
            Column(Modifier.heightIn(max = 280.dp).verticalScroll(rememberScrollState())) {
                Text(draft.text)
                if (failed) Text("Couldn’t queue your reply. Try again or cancel.")
            }
        },
        confirmButton = {
            TextButton(enabled = !sending, onClick = {
                sending = true
                scope.launch {
                    val account = try { identity.cachedSession() } catch (_: IdentityError) { null }
                    val session = account?.text("sessionId")
                    if (pending === draft && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        session != null && identity.isPairedSession(offer.mac, session)
                    ) {
                        // Pass a text-only draft to the existing Rust outbox. No notification
                        // data can select another conversation or supply attachments or tools.
                        val chat = offer.current(context)
                        if (chat != null && !chat.send(ChiefDraft(draft.text, null, offer.message))) {
                            failed = true
                            sending = false
                            return@launch
                        }
                    }
                    discard()
                }
            }) { Text("Send") }
        },
        dismissButton = { TextButton(onClick = ::discard) { Text("Cancel") } },
    )
}
