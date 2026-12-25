package dev.cmux.android

import android.Manifest
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.collectLatest
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.findViewTreeLifecycleOwner
import androidx.compose.ui.platform.LocalView
import org.json.JSONArray

private const val CHANNEL = "cmux.events"
private const val NOTICE_ID = 1
private const val REQUEST_OWNER = "cmux.feed.requestOwner"
internal const val NOTICE_LEVEL = "notifications.level"
internal const val NOTICE_PREVIEWS = "notifications.previews"
internal fun noticeMacKey(id: String) = "notifications.mac.$id"

internal fun allowsFeedNotices(context: Context): Boolean {
    if (Build.VERSION.SDK_INT >= 33 &&
        context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
    ) return false
    val manager = context.getSystemService(NotificationManager::class.java) ?: return false
    return manager.areNotificationsEnabled() &&
        manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
}

internal fun clearFeedNotifications(context: Context) {
    stopFeedNotificationService(context)
    clearFeedBanners(context)
}

private fun clearFeedBanners(context: Context) {
    clearNoticeReplies()
    val manager = context.getSystemService(NotificationManager::class.java) ?: return
    manager.activeNotifications.filter { it.notification.channelId == CHANNEL }.forEach {
        manager.cancel(it.tag, it.id)
    }
}

private val categories by lazy { noticeCategories() }

internal fun postNotice(
    context: Context, prefs: SharedPreferences, mac: String, id: String,
    kind: NoticeKind, text: String, target: String, token: String,
    actions: Boolean = true, chief: ChiefNoticeSource? = null,
    actionTarget: String? = null, actionToken: String? = null,
    actionEvent: String? = null, actionSpecs: List<NoticeActionSpec> = emptyList(),
    capabilityScope: String? = null,
    terminal: TerminalNoticeSource? = null,
) {
    if (!prefs.getBoolean("notifications", true) || !prefs.getBoolean(noticeMacKey(mac), true) ||
        kind.level > NoticeLevel.saved(prefs.getString(NOTICE_LEVEL, null)) || !allowsFeedNotices(context)
    ) return
    val manager = context.getSystemService(NotificationManager::class.java) ?: return
    val tag = noticeTag(mac, id)
    val macRequest = kind == NoticeKind.QUESTION && target == "feed" && id.startsWith("feed-") && token == id
    if (macRequest && (!BuildConfig.DEBUG || !prefs.getBoolean("feed", false))) return
    // Build a data-only route. The app checks the destination through the Rust catalog
    // after unlock. Neither the reply contents nor a permission grant travel in this intent.
    val route = if (macRequest) macFeedToken(mac, id) else token
    val uri = Uri.Builder().scheme("cmux").authority(target).appendPath(route).build()
    val intent = Intent(Intent.ACTION_VIEW, uri, context, MainActivity::class.java)
    val tap = PendingIntent.getActivity(context, tag.hashCode(), intent, PendingIntent.FLAG_IMMUTABLE)
    val locked = prefs.getBoolean("lock", false) ||
        context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked != false
    val body = noticeBody(text, prefs.getBoolean(NOTICE_PREVIEWS, false), locked)
    val redacted = Notification.Builder(context, CHANNEL)
        .setSmallIcon(R.drawable.ic_cmux).setContentTitle("cmux")
        .setContentText("New notification from your Mac").build()
    val builder = Notification.Builder(context, CHANNEL)
        .setSmallIcon(R.drawable.ic_cmux).setContentTitle(kind.title)
        .setContentText(body).setStyle(Notification.BigTextStyle().bigText(body))
        .setContentIntent(tap).setAutoCancel(true).setOnlyAlertOnce(true)
        .setVisibility(Notification.VISIBILITY_SECRET).setPublicVersion(redacted)
        .setTimeoutAfter(60 * 60 * 1000L).setLocalOnly(true)
    // A delivered Mac request can outlive the process. Tag only the owner,
    // without embedding the event, its text, or a URL in notification extras.
    if (macRequest) {
        builder.addExtras(android.os.Bundle().apply { putString(REQUEST_OWNER, noticeTag(mac, "feed-")) })
    }
    if (chief != null && !locked && kind == NoticeKind.CHIEF) {
        chiefReplyAction(context, chief, mac, token, tag, NOTICE_ID, body)?.let { builder.addAction(it) }
    }
    if (actions && !macRequest) {
        if (terminal != null) {
            terminalReplyAction(context, terminal, kind, mac, tag, NOTICE_ID, body)?.let { builder.addAction(it) }
        }
        if (kind.category != null) {
            val specs = actionSpecs.ifEmpty {
                noticeAction(kind, categories)?.let { listOf(NoticeActionSpec(FeedAction.OPEN, it)) }.orEmpty()
            }
            specs.forEach { spec ->
            // Action taps are view-only. For a signed question/permission,
            // route the action to Feed. The Feed reducer re-reads the Mac's
            // pending state before any decision. Never put an approval, text
            // or permission in the PendingIntent itself.
            val actionTap = if (actionEvent != null && spec.action != FeedAction.OPEN) {
                val capability = capabilityScope?.let { scope ->
                    actionEvent?.let { event ->
                        if (spec.answerIndex != null) FeedActionCapability.issueAnswer(event, spec.answerIndex, scope)
                        else FeedActionCapability.issue(event, spec.action, scope)
                    }
                }
                if (capability == null) return@forEach
                val actionIntent = Intent(context, FeedActionActivity::class.java)
                    // Include an unrelated opaque ID in Intent identity so two
                    // events cannot alias. Never put the capability itself in
                    // a URI that platform logging could retain.
                    .setData(Uri.parse("cmux-internal://feed-action/${java.util.UUID.randomUUID()}"))
                    .putExtra(FEED_ACTION_CAPABILITY, capability)
                PendingIntent.getActivity(context, (tag.hashCode() * 31) xor spec.action.ordinal,
                    actionIntent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT)
            } else if (actionTarget != null && actionToken != null) {
                val actionUri = Uri.Builder().scheme("cmux").authority(actionTarget).appendPath(actionToken).build()
                val actionIntent = Intent(Intent.ACTION_VIEW, actionUri, context, MainActivity::class.java)
                PendingIntent.getActivity(context, (tag.hashCode() * 31) xor 1, actionIntent,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT)
            } else tap
            val action = Notification.Action.Builder(Icon.createWithResource(context, R.drawable.ic_cmux), spec.label, actionTap)
            if (Build.VERSION.SDK_INT >= 31) action.setAuthenticationRequired(true)
                builder.addAction(action.build())
            }
        }
    }
    try {
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "Activity", NotificationManager.IMPORTANCE_DEFAULT))
        if (Build.VERSION.SDK_INT < 33 ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) manager.notify(tag, NOTICE_ID, builder.build())
    } catch (_: SecurityException) {
        // Revocation between permission check and post must not terminate the live reader.
    }
}

internal fun postChiefNotification(
    context: Context, prefs: SharedPreferences, macId: String, conversationId: String,
    messageId: String, text: String, source: ChiefNoticeSource,
) {
    if (prefs.getBoolean("chief.mute.false.$macId.$conversationId", false)) return
    postNotice(context, prefs, macId, "chief:$conversationId:$messageId", NoticeKind.CHIEF,
        text, "conversation", conversationId, chief = source)
}

@Composable
internal fun MacFeedNoticeEffect(requests: MacNeedsYouFeed, team: String, done: Set<String>) {
    val context = LocalContext.current.applicationContext
    LaunchedEffect(requests, team, done) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return@LaunchedEffect
        requests.snapshots.collectLatest { snapshots ->
            if (snapshots.none { it.value.live && it.value.team == team }) return@collectLatest
            val closed = withContext(Dispatchers.IO) {
                val delivered = manager.activeNotifications.mapNotNull { entry ->
                    if (entry.id != NOTICE_ID || entry.notification.channelId != CHANNEL) return@mapNotNull null
                    val owner = entry.notification.extras?.getString(REQUEST_OWNER) ?: return@mapNotNull null
                    val tag = entry.tag ?: return@mapNotNull null
                    owner to tag
                }
                closedMacFeedBanners(team, snapshots, done, delivered)
            }
            if (requests.enabledTeam.value == team && requests.snapshots.value == snapshots) {
                for (tag in closed) manager.cancel(tag, NOTICE_ID)
            }
        }
    }
}

private fun FeedPost.allowed(marks: FeedMarks) =
    id !in marks.read && id !in marks.done && workspaceId !in marks.muted && noticeKind() != null

/** Only the authenticated link emits here. A raw notification includes program-provided
 * text, so map the surface against this Mac's tree and use a public tab ID for navigation.
 * This stream has no replay and never sees cached Feed pages. */
@Composable
internal fun rememberFeedNotificationConnection(session: LiveSession): State<Boolean> {
    val prefs = LocalPrefs.current
    val context = LocalContext.current.applicationContext
    val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
    val live = session
    val identity = LocalIdentity.current
    NotificationReplyHost(context, prefs, identity, session, lifecycle)
    LaunchedEffect(session, identity) {
        identity.sessionExpired.collect { expired ->
            if (expired) stopFeedNotificationService(context, session)
        }
    }
    DisposableEffect(prefs, session) {
        val changes = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == "activeTeam" || key == "lock" || key == "notifications" ||
                key == "live.mac.${session.teamId.value}" || key == noticeMacKey(session.macId.value.orEmpty())
            ) stopFeedNotificationService(context, session)
            if (key == null || key == "activeTeam" || key == "lock" || key.startsWith("notifications") ||
                key.startsWith("chief.mute.") || key.endsWith(".muted")) clearFeedBanners(context)
        }
        prefs.registerOnSharedPreferenceChangeListener(changes)
        onDispose {
            stopFeedNotificationService(context, session)
            prefs.unregisterOnSharedPreferenceChangeListener(changes)
        }
    }
    LaunchedEffect(session, lifecycle) {
        live.teamId.collectLatest { expected ->
            if (expected == null) return@collectLatest
            val session = runCatching { identity.cachedSession() }.getOrNull()
                ?: return@collectLatest
            val accountId = session.text("id") ?: return@collectLatest
            val sessionId = session.text("sessionId") ?: return@collectLatest
            val capabilityScope = "$accountId|$sessionId|$expected"
            fun current(mac: String) = !identity.sessionExpired.value && live.teamId.value == expected &&
                (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) ||
                    mac == live.macId.value && retainingNotifications(live))
            val seen = linkedSetOf<String>()
            live.notifications.collect { event ->
                val mac = event.text("macId") ?: return@collect
                if (!current(mac) || !allowsFeedNotices(context)) return@collect
                // A sealed envelope, when present, takes the strict Mac-signed path.
                // No untrusted extra or failed opening can fall through to terminal output.
                if (event.has("cmuxMobile")) {
                    val notice = identity.openNotification(mac, event) ?: return@collect
                    val (target, token) = notice.target ?: return@collect
                    if (!current(mac) || mac != live.macId.value || !seen.add(noticeTag(mac, notice.event))) return@collect
                    if (seen.size > 512) seen.remove(seen.first())
                    val marks = FeedMarks(prefs, "feed.$expected")
                    if (target == "feed" && notice.kind == NoticeKind.QUESTION && notice.event.startsWith("feed-")) {
                        val owner = noticeTag(mac, "feed-")
                        val tag = noticeTag(mac, notice.event)
                        val delivered = listOf(owner to tag)
                        if (closedMacFeedBanners(expected, live.macRequests.snapshots.value, marks.done, delivered)
                                .isNotEmpty()) return@collect
                    }
                    if (notice.event in marks.read || notice.event in marks.done ||
                        notice.workspace?.let { "$mac:$it" in marks.muted } == true ||
                        (target == "conversation" && prefs.getBoolean("chief.mute.false.$mac.$token", false))
                    ) return@collect
                    postNotice(context, prefs, mac, notice.event, notice.kind,
                        if (notice.previews) notice.body else "", target, token,
                        actionTarget = noticeActionDestination(notice)?.first,
                        actionToken = noticeActionDestination(notice)?.second,
                        actionEvent = notice.event,
                        actionSpecs = notice.actionSpecs,
                        capabilityScope = capabilityScope,
                        actions = !notice.terminalAgent && notice.fresh(System.currentTimeMillis() / 1000))
                    return@collect
                }
                val id = feedNotificationId(event) ?: return@collect
                val surface = (event.opt("surface") as? Number)?.toInt() ?: return@collect
                if (!seen.add(noticeTag(mac, id))) return@collect
                if (seen.size > 512) seen.remove(seen.first())
                val (post, tab) = try {
                    withContext(Dispatchers.Default) {
                        val places = FeedPlaces(mac, live.workspaces.value)
                        val posts = terminalPosts(mac, places, JSONArray().put(event), mapOf(id to event))
                        posts.singleOrNull() to places.terminalTabIds[surface]
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    return@collect
                }
                if (!current(mac) || post == null || tab == null ||
                    !post.allowed(FeedMarks(prefs, "feed.$expected"))) return@collect
                val kind = post.noticeKind() ?: return@collect
                postNotice(context, prefs, mac, post.id, kind, post.row.text, "tab", tab,
                    terminal = TerminalNoticeSource(live, post).takeIf { terminalReplyEligible(post) })
            }
        }
    }
    return remember(session) { derivedStateOf { retainingNotifications(session) } }
}

/** Track agent requests while Feed is enabled. The terminal stream above works independently. */
@Composable
internal fun FeedNoticeEffect(posts: List<FeedPost>, marks: FeedMarks) {
    if (LocalDemo.current) return
    val context = LocalContext.current.applicationContext
    val prefs = LocalPrefs.current
    val mac by LocalLive.current.macId.collectAsState()
    val cursor = remember(marks, mac) { NoticeCursor(System.currentTimeMillis()) }
    val outstanding = remember(cursor) { mutableSetOf<String>() }
    DisposableEffect(cursor) {
        onDispose {
            val manager = context.getSystemService(NotificationManager::class.java)
            for (tag in outstanding) manager?.cancel(tag, NOTICE_ID)
        }
    }
    LaunchedEffect(cursor, posts, marks.read, marks.done, marks.muted) {
        val active = posts.filter { it.sourceMac == mac && it.allowed(marks) }
        val tags = if (outstanding.isEmpty()) emptySet() else active.filterNot { it.terminal }
            .mapTo(mutableSetOf()) { noticeTag(it.sourceMac, it.id) }
        val manager = context.getSystemService(NotificationManager::class.java) ?: return@LaunchedEffect
        for (expired in outstanding - tags) manager.cancel(expired, NOTICE_ID)
        outstanding.retainAll(tags)
        val arrived = cursor.arrivals(posts, System.currentTimeMillis())
        if (!allowsFeedNotices(context)) return@LaunchedEffect
        for (item in arrived.filter { it.sourceMac == mac && it.allowed(marks) }.take(4)) {
            val kind = item.noticeKind() ?: continue
            postNotice(context, prefs, item.sourceMac, item.id, kind,
                item.row.questions.firstOrNull()?.prompt ?: item.row.text, "session", item.tabId)
            outstanding.add(noticeTag(item.sourceMac, item.id))
        }
        // Acknowledgements also retire the terminal notifications issued by the live collector.
        val closed = posts.filter { it.terminal && !it.allowed(marks) }
        if (closed.isNotEmpty()) {
            val visible = manager.activeNotifications.mapTo(mutableSetOf()) { it.tag }
            if (visible.isEmpty()) return@LaunchedEffect
            for (item in closed) {
                val tag = noticeTag(item.sourceMac, item.id)
                if (tag in visible) manager.cancel(tag, NOTICE_ID)
            }
        }
    }
}
