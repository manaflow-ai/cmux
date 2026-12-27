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
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

private const val REMOTE_TEXT = "dev.cmux.android.REPLY_TEXT"
private const val TERMINAL_TEXT = "dev.cmux.android.TERMINAL_REPLY_TEXT"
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

/** A signed terminal notification that may accept one guarded text reply.
 * The source post is retained only in memory. The RemoteInput contains text,
 * never a Mac, tab, session or notification identifier. */
internal class TerminalNoticeSource(val live: LiveSession, val post: FeedPost)

internal fun terminalReplyEligible(post: FeedPost): Boolean =
    post.terminal && post.row.resolved == null && !post.needsInput && post.takesReply && post.replyable

private class NoticeOwner(
    val live: LiveSession, val identity: IdentityService, val prefs: SharedPreferences,
)

private enum class ReplyRoute { LIVE, MAILBOX, STATUS }

private class ReplyOffer(
    val owner: NoticeOwner, session: ChiefSession, val mac: String, val team: String,
    val thread: String, val message: String, val tag: String, val id: Int, val body: String,
    val issued: Long = SystemClock.elapsedRealtime(),
) {
    private val source = WeakReference(session)
    private val provider = session.engine.consentKey
    private val original = session.rows.lastOrNull()?.body
    val binding = owner.identity.chiefMailboxBinding(mac)

    fun route(context: Context) = when {
        current(context) != null -> ReplyRoute.LIVE
        current(context, ReplyRoute.MAILBOX) != null -> ReplyRoute.MAILBOX
        else -> null
    }

    fun current(context: Context, route: ReplyRoute = ReplyRoute.LIVE): ChiefSession? {
        val chat = source.get() ?: return null
        val prefs = owner.prefs
        val now = SystemClock.elapsedRealtime()
        if (owner !== currentOwner || now < issued || now - issued > WINDOW ||
            owner.identity.sessionExpired.value || owner.live.teamId.value != team || owner.live.macId.value != mac ||
            chat.demo || chat.macId != mac || chat.conversationId != thread || !chat.agreed ||
            chat.engine.consentKey != provider ||
            !prefs.getStringSet("chief.agreements", emptySet()).orEmpty().containsAll(chat.engine.consentScope) ||
            prefs.getBoolean("lock", false) || !prefs.getBoolean("notifications", true) ||
            !prefs.getBoolean(noticeMacKey(mac), true) || prefs.getBoolean(chat.muteKey, false) ||
            !allowsFeedNotices(context) ||
            context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked != false
        ) return null
        when (route) {
            ReplyRoute.LIVE -> if (!owner.identity.isPaired(mac) || !chat.canSend ||
                !NoticeTarget(team, mac).matches(owner.live.teamId.value, owner.live.macId.value, owner.live.status.value)
            ) return null
            ReplyRoute.MAILBOX -> {
                // Only a roster-confirmed offline Mac. A refusal, an unpaired Mac,
                // a failed connection, or a full Chief outbox never authorizes this route.
                val device = owner.live.macs.value.singleOrNull { it.id == mac && it.teamId == team }
                if (binding == null || !canOfferChiefMailbox(device?.online, owner.live.status.value[mac],
                        chat.state, chat.canQueue)) return null
            }
            // A later message may be our own successfully delivered reply. Status reads
            // still recheck this account and these keys but need no unchanged transcript.
            ReplyRoute.STATUS -> return chat.takeIf {
                binding != null && owner.live.macs.value.any { it.id == mac && it.teamId == team }
            }
        }
        val row = chat.rows.lastOrNull() ?: return null
        return chat.takeIf {
            row.id == message && !row.mine && !row.retracted && row.body == original &&
                noticeBody(row.body, prefs.getBoolean(NOTICE_PREVIEWS, false), false) == body
        }
    }
}

private class TerminalReplyOffer(
    val owner: NoticeOwner, val source: TerminalNoticeSource, val kind: NoticeKind,
    val tag: String, val id: Int, val body: String,
    val issued: Long = SystemClock.elapsedRealtime(),
) {
    val mac get() = source.post.sourceMac
    val team get() = owner.live.teamId.value

    fun current(context: Context): Boolean {
        val now = SystemClock.elapsedRealtime()
        val prefs = owner.prefs
        val locked = context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked != false
        return owner === currentOwner && owner.live === source.live && now >= issued && now - issued <= WINDOW &&
            !owner.identity.sessionExpired.value && team != null && owner.live.macId.value == mac &&
            owner.live.status.value[mac] == LiveStatus.CONNECTED && owner.identity.isPaired(mac) &&
            terminalReplyEligible(source.post) && !prefs.getBoolean("lock", false) &&
            prefs.getBoolean("notifications", true) && prefs.getBoolean(noticeMacKey(mac), true) &&
            allowsFeedNotices(context) && !locked
    }
}

private class ReplyDraft(val offer: ReplyOffer, val text: String) {
    val createdAt = System.currentTimeMillis() / 1000
    val entered = SystemClock.elapsedRealtime()
    var attempt by mutableStateOf<ChiefMailboxAttempt?>(null)
    var result by mutableStateOf<ChiefMailboxStatus?>(null)
}

private var currentOwner: NoticeOwner? = null
private val offers = linkedMapOf<Uri, ReplyOffer>()
private val terminalOffers = linkedMapOf<Uri, TerminalReplyOffer>()
private var pending by mutableStateOf<ReplyDraft?>(null)

internal fun clearNoticeReplies() {
    offers.clear()
    terminalOffers.clear()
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

internal fun terminalReplyAction(
    context: Context, source: TerminalNoticeSource, kind: NoticeKind,
    mac: String, tag: String, id: Int, body: String,
): Notification.Action? {
    if (Build.VERSION.SDK_INT < 31 || source.post.sourceMac != mac || !terminalReplyEligible(source.post)) return null
    val owner = currentOwner ?: return null
    if (owner.live !== source.live) return null
    val offer = TerminalReplyOffer(owner, source, kind, tag, id, body)
    if (!offer.current(context)) return null
    val uri = Uri.fromParts("cmux-terminal-reply", UUID.randomUUID().toString(), null)
    terminalOffers.entries.removeAll { it.value.tag == tag || offer.issued - it.value.issued > WINDOW }
    while (terminalOffers.size >= 32) terminalOffers.remove(terminalOffers.keys.first())
    terminalOffers[uri] = offer
    val intent = Intent(context, NotificationReplyReceiver::class.java).setAction(DRAFT).setData(uri)
    val reply = PendingIntent.getBroadcast(context, 0, intent,
        PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_MUTABLE)
    return Notification.Action.Builder(Icon.createWithResource(context, R.drawable.ic_cmux), "Reply", reply)
        .setAuthenticationRequired(true)
        .setSemanticAction(Notification.Action.SEMANTIC_ACTION_REPLY)
        .setAllowGeneratedReplies(false)
        .addRemoteInput(RemoteInput.Builder(TERMINAL_TEXT).setLabel("Reply to terminal").build()).build()
}

private fun activeNotice(
    context: Context, offerTag: String, offerId: Int, issued: Long, kind: NoticeKind, body: String,
): Notification? {
    val manager = context.getSystemService(NotificationManager::class.java) ?: return null
    val banner = manager.activeNotifications.firstOrNull { it.tag == offerTag && it.id == offerId }?.notification ?: return null
    val title = banner.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
    val shown = banner.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
    return banner.takeIf {
        noticeReplyMatches(issued, SystemClock.elapsedRealtime(), kind.title, body, title, shown)
    }
}

class NotificationReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != DRAFT || pending != null) return
        val uri = intent.data ?: return
        val terminal = terminalOffers.remove(uri)
        if (terminal != null) {
            receiveTerminal(context, intent, terminal)
            return
        }
        val offer = offers.remove(uri) ?: return
        if (offer.route(context) == null) return
        val text = try {
            noticeReplyText(RemoteInput.getResultsFromIntent(intent)?.getCharSequence(REMOTE_TEXT))
        } catch (_: RuntimeException) {
            null
        } ?: return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        try {
            val banner = activeNotice(context, offer.tag, offer.id, offer.issued, NoticeKind.CHIEF, offer.body) ?: return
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

    private fun receiveTerminal(context: Context, intent: Intent, offer: TerminalReplyOffer) {
        if (!offer.current(context)) return
        val text = try {
            noticeReplyText(RemoteInput.getResultsFromIntent(intent)?.getCharSequence(TERMINAL_TEXT))
        } catch (_: RuntimeException) {
            null
        } ?: return
        if (activeNotice(context, offer.tag, offer.id, offer.issued, offer.kind, offer.body) == null) return
        val pendingResult = goAsync()
        kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.IO).launch {
            try {
                val sent = kotlinx.coroutines.withTimeoutOrNull(8_000L) {
                    if (!offer.current(context)) false
                    else {
                        offer.source.live.replyToTerminalNotification(offer.source.post, text)
                        true
                    }
                } == true
                if (sent) context.getSystemService(NotificationManager::class.java)
                    ?.cancel(offer.tag, offer.id)
            } catch (_: Exception) {
                // Keep the original banner. The guarded send either completed or
                // was refused, and a later tap can inspect the terminal safely.
            } finally {
                pendingResult.finish()
            }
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
    LaunchedEffect(owner) {
        combine(live.teamId, live.macId) { team, mac -> team to mac }.collect { (team, mac) ->
            if (currentOwner !== owner) return@collect
            fun stale(offer: ReplyOffer) = team != offer.team || mac != offer.mac
            offers.entries.removeAll { stale(it.value) }
            terminalOffers.entries.removeAll { team != it.value.team || mac != it.value.mac }
            if (pending?.offer?.let(::stale) == true) pending = null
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
    val statuses by live.status.collectAsState()
    val devices by live.macs.collectAsState()
    val team by live.teamId.collectAsState()
    val mac by live.macId.collectAsState()
    val reviewing = draft.attempt != null
    val route = when {
        owner !== offer.owner || team != offer.team || mac != offer.mac -> null
        reviewing -> ReplyRoute.STATUS.takeIf { offer.current(context, it) != null }
        statuses[offer.mac] == LiveStatus.OFFLINE && devices.none { it.id == offer.mac } -> null
        else -> offer.route(context)
    }
    if (route == null) {
        SideEffect { discard() }
        return
    }
    val scope = rememberCoroutineScope()
    var sending by remember(draft) { mutableStateOf(false) }
    var failed by remember(draft) { mutableStateOf(false) }
    val result = draft.result ?: if (reviewing && !sending) {
        if (draft.attempt?.attempted == true) ChiefMailboxStatus.UNCONFIRMED else ChiefMailboxStatus.UNAVAILABLE
    } else null
    val terminal = result != null && result != ChiefMailboxStatus.UNCONFIRMED
    fun active() = pending === draft && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
    fun send() {
        if (sending || !active()) return
        if (terminal) {
            discard()
            return
        }
        sending = true
        scope.launch {
            try {
                if (route != ReplyRoute.LIVE) {
                    val binding = offer.binding ?: return@launch discard()
                    val attempt = draft.attempt ?: ChiefMailboxAttempt(binding, offer.thread, draft.text, draft.createdAt)
                        .also { draft.attempt = it }
                    draft.result = try {
                        attempt.submit(identity) { write ->
                            val path = if (write) ReplyRoute.MAILBOX else ReplyRoute.STATUS
                            active() && offer.current(context, path) != null &&
                                (!write || SystemClock.elapsedRealtime() - draft.entered in 0L..535_000L)
                        }
                    } catch (_: IdentityError) {
                        if (attempt.attempted) ChiefMailboxStatus.UNCONFIRMED else ChiefMailboxStatus.UNAVAILABLE
                    }
                    if (draft.result == ChiefMailboxStatus.INVALID) discard()
                    return@launch
                }
                val account = try { identity.cachedSession() } catch (_: IdentityError) { null }
                val session = account?.text("sessionId")
                val binding = offer.binding
                if (active() && draft.attempt == null && session != null && identity.isPairedSession(offer.mac, session) &&
                    (binding == null || binding.unchanged(identity.chiefMailboxBinding(offer.mac)))
                ) {
                    val chat = offer.current(context)
                    if (chat == null && offer.route(context) == ReplyRoute.MAILBOX) return@launch
                    if (chat != null && !chat.send(ChiefDraft(draft.text, null, offer.message))) {
                        failed = true
                        return@launch
                    }
                }
                discard()
            } finally {
                sending = false
            }
        }
    }
    AlertDialog(
        onDismissRequest = ::discard,
        title = { Text(when {
            reviewing -> "Encrypted reply"
            route == ReplyRoute.MAILBOX -> "Send to Chief when your Mac reconnects?"
            else -> "Send this reply to Chief?"
        }) },
        text = {
            Column(Modifier.heightIn(max = 280.dp).verticalScroll(rememberScrollState())) {
                Text(draft.text)
                when {
                    sending && reviewing -> Text("Checking with your Mac…")
                    result == ChiefMailboxStatus.APPLIED -> Text("Your Mac confirmed this reply.")
                    result == ChiefMailboxStatus.REJECTED -> Text("Your Mac declined this reply. Open Chief to review the conversation.")
                    result == ChiefMailboxStatus.UNCONFIRMED -> Text("Your Mac hasn’t confirmed the reply. Check its status before sending another message.")
                    result == ChiefMailboxStatus.EXPIRED -> Text("The reply expired without confirmation. Check Chief before sending another message.")
                    result == ChiefMailboxStatus.UNAVAILABLE -> Text("Couldn’t send this reply. Open Chief to continue.")
                    route == ReplyRoute.MAILBOX -> Text("Your Mac is offline. cmux can hold this encrypted text for up to nine minutes after you drafted it.")
                    failed -> Text("Couldn’t queue your reply. Try again or cancel.")
                    else -> Unit
                }
            }
        },
        confirmButton = {
            TextButton(enabled = !sending, onClick = ::send) {
                Text(when {
                    terminal -> "Done"
                    reviewing -> "Check status"
                    route == ReplyRoute.MAILBOX -> "Send encrypted reply"
                    else -> "Send"
                })
            }
        },
        dismissButton = {
            if (!terminal) TextButton(onClick = ::discard) { Text(if (reviewing) "Close" else "Cancel") }
        },
    )
}
