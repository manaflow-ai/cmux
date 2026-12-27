package dev.cmux.android

import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.findViewTreeLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

internal sealed interface FeedSubmission {
    data class Decision(val action: FeedAction) : FeedSubmission
    data class Answers(val values: Map<String, AgentAnswer>) : FeedSubmission
    data class Reply(val text: String) : FeedSubmission
}

@Composable
internal fun rememberFeedModel(start: String, team: String): FeedModel {
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val model = remember(live, demo, start, team) { FeedModel(start, team, if (demo) null else live, identity) }
    if (!demo) {
        val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
        val macId by live.macId.collectAsState()
        val connections by live.status.collectAsState()
        val status = macId?.let { connections[it] }
        LaunchedEffect(model, live) {
            // The Mac app's requests belong to every paired Mac on this team,
            // independently of the selected terminal or agent connection.
            combine(live.macRequests.snapshots, live.macs) { snapshots, macs ->
                val names = macs.filter { "feed.${it.teamId}" == team }.associate { it.id to it.name }
                macFeedPosts(team, snapshots, names)
            }.flowOn(Dispatchers.Default).collect { model.replaceMacRequests(it) }
        }
        LaunchedEffect(model, macId) { model.connect(macId) }
        LaunchedEffect(model, macId) {
            val target = macId ?: return@LaunchedEffect
            // A new tree can name surfaces missing on first read. Avoid reading the entire
            // notification ledger for title and progress changes on each keystroke.
            live.workspaces.map { FeedPlaces(target, it).let { places ->
                places.terminals.mapValues { entry -> entry.value.id } to
                    places.sessions.mapValues { entry -> entry.value.id }
            } }
                .flowOn(Dispatchers.Default).distinctUntilChanged().drop(1).conflate().collect { model.refresh() }
        }
        LaunchedEffect(model, macId, status, lifecycle) {
            val target = macId ?: return@LaunchedEffect
            if (status == LiveStatus.CONNECTED) lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                live.feedUpdates(target).collect { model.refresh() }
            }
        }
        LaunchedEffect(model, macId, lifecycle) {
            val target = macId ?: return@LaunchedEffect
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                snapshotFlow { model.posts }.conflate().collect { model.readReplies(target) }
            }
        }
        LaunchedEffect(model, lifecycle) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                live.notifications.onEach { model.notification(it) }.conflate().collect { model.refresh() }
            }
        }
    }
    return model
}

internal class FeedModel(
    private val scene: String,
    private val team: String,
    private val live: LiveSession?,
    private val identity: IdentityService,
) {
    private val demo = live == null
    private var offline = demo && scene == "feed-offline"
    private var history by mutableStateOf(if (demo) demoPosts(scene) else emptyList())
    private var requests by mutableStateOf(emptyList<FeedPost>())
    val posts by derivedStateOf { mergeMacFeedPosts(history, requests) }

    fun replaceMacRequests(next: List<FeedPost>) { requests = next }
    var mac: String? = null
        private set
    var connecting by mutableStateOf(!demo || scene == "feed-loading")
        private set
    var refreshing by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(if (offline || demo && scene == "feed-error") "Not connected to your Mac." else null)
        private set
    var pending by mutableStateOf(if (demo && scene == "feed-sending") setOf("f-permission") else emptySet<String>())
        private set
    val replies = mutableStateMapOf<String, List<String>>()
    val failures = mutableStateMapOf<String, String>().apply {
        if (demo && scene == "feed-send-error") put("f-permission", "Couldn’t confirm delivery. Open the tab to check before retrying.")
    }
    private val attempts = mutableMapOf<String, Pair<String, String>>()
    private val events = linkedMapOf<String, JSONObject>()
    private val readLock = Mutex()
    private val fullReplies = mutableMapOf<String, String>()
    private var archiveSession: String? = null
    private var generation = 0

    fun clearError() { error = null }

    // The timeline stays visible while the Mac comes back. The live watch sends a
    // fresh read as soon as its subscription is accepted on the new connection.
    suspend fun retry() {
        val session = live
        if (session != null && mac?.let { session.status.value[it] } != LiveStatus.CONNECTED) {
            session.refresh()
            return
        }
        refresh()
    }

    private fun demoPosts(scene: String): List<FeedPost> {
        val now = System.currentTimeMillis()
        val all = FeedSamples.posts(now)
        return when (scene) {
            "feed-empty", "feed-loading" -> emptyList()
            "feed-swipe", "feed-sending", "feed-send-error" -> all.drop(2)
            "feed-denied" -> all.drop(2).map {
                if (it.id == "f-permission") it.copy(row = it.row.copy(resolved = "Denied")) else it
            }
            "feed-answered" -> all.map {
                if (it.id == "f-question") it.copy(row = it.row.copy(
                    resolved = "You answered\nRelease · Nightly\nChangelog · Feed inline answers, Diff viewer\nNotify · Yes, post it",
                )) else it
            }
            "feed-stack" -> all.dropWhile { it.id != "f-run-4" }
            // The dedicated terminal scene adds an open request. FeedMockData.mockItems
            // itself contains only the release question and the staging approval.
            "feed-terminal" -> listOf(FeedPost(
                "f-terminal", "MacBook Pro", "ghostty", "t-shell", "Terminal",
                AgentRow("f-terminal", AgentRowKind.NOTICE, "The terminal agent is waiting for your input."),
                now - 720_000L, terminal = true, needsInput = true,
            )) + all.dropWhile { it.id != "f-math" }
            "feed-show-more" -> all.dropWhile { it.id != "f-long" }
            "feed-reply" -> all.drop(1)
            "feed-long" -> (0 until 40).flatMap { page ->
                all.map { it.copy(id = "$page-${it.id}", createdAt = it.createdAt - page * 7_200_000L) }
            }
            else -> all
        }
    }

    fun demoArrivals() {
        if (demo) history = (FeedSamples.arrivals(System.currentTimeMillis()) + history).distinctBy { it.id }
    }

    fun notification(event: JSONObject) {
        val id = feedNotificationId(event) ?: return
        if (event.text("macId") != mac) return
        events[id] = event
        if (events.size > 200) events.remove(events.keys.first())
    }

    suspend fun connect(macId: String?) {
        if (demo) return
        generation++
        mac = macId
        events.clear()
        attempts.clear()
        fullReplies.clear()
        archiveSession = null
        history = emptyList()
        replies.clear()
        failures.clear()
        connecting = macId != null
        val (owner, cached) = withContext(Dispatchers.IO) {
            try {
                val account = identity.session()
                account.text("sessionId") to restoreFeed(identity.readFeed(account), team)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { null to emptyList<FeedPost>() }
        }
        if (mac != macId) return
        archiveSession = owner
        if (history.isEmpty()) history = cached.filter { macId == null || it.sourceMac == macId }
        refresh()
    }

    suspend fun readReplies(target: String) {
        val link = live ?: return
        val started = generation
        val needed = posts.asSequence().filter {
            !it.terminal && it.sourceMac == target && it.turn != null &&
                it.lastSeq > 0 && it.row.kind == AgentRowKind.RESPONSE
        }.take(40).filterNot { it.id in fullReplies }.toList()
        if (needed.isEmpty()) return
        val completed = readPart { link.completeFeedReplies(target, needed) } ?: return
        if (started != generation || mac != target || link.macId.value != target) return
        fullReplies.putAll(completed)
        history = history.map(::hydrate)
    }

    private fun hydrate(post: FeedPost): FeedPost {
        val text = fullReplies[post.id]?.takeIf { it.isNotBlank() && it != post.row.text } ?: return post
        return post.copy(row = post.row.copy(text = text))
    }

    fun canReveal(post: FeedPost): Boolean {
        val owner = live ?: return false
        val current = owner.teamId.value ?: return false
        if (team != "feed.$current" || !owner.ownsFeedMac(current, post.sourceMac)) return false
        val request = post.macRequest ?: return post in history && owner.macId.value == post.sourceMac
        val snapshot = owner.macRequests.snapshots.value[post.sourceMac] ?: return false
        return snapshot.team == current && snapshot.live && request in snapshot.requests && post in requests
    }

    fun canOpen(post: FeedPost): Boolean {
        val request = post.macRequest ?: return demo || live?.macId?.value == post.sourceMac && post in history
        val owner = live ?: return false
        val snapshot = owner.macRequests.snapshots.value[post.sourceMac] ?: return false
        return post in requests && "feed.${snapshot.team}" == team &&
            owner.ownsFeedMac(snapshot.team, post.sourceMac) && request in snapshot.requests && request.url != null
    }

    suspend fun refresh() = readLock.withLock {
        if (demo) {
            if (connecting) history = demoPosts("feed")
            else if (error == null) demoArrivals()
            connecting = false
            offline = false
            error = null
            return@withLock
        }
        val target = mac
        if (target == null || live == null || target != live.macId.value) {
            error = "Not connected to your Mac."
            return@withLock
        }
        val started = generation
        refreshing = !connecting
        try {
            val known = events.toMap()
            val fresh = withContext(Dispatchers.IO) {
                withTimeoutOrNull(20_000) {
                    loadFeed(live, target, known)
                }
            }
            if (started != generation || target != live.macId.value) return@withLock
            if (fresh == null) {
                error = "The Mac didn’t respond. Try again."
                return@withLock
            }
            val (terminal, chats) = fresh
            val macName = live.macs.value.firstOrNull { it.id == target }?.name ?: "Mac"
            val merged = mergeFeed(history, terminal, chats).map { hydrate(it).copy(mac = macName) }
            fullReplies.keys.retainAll(merged.mapTo(mutableSetOf()) { it.id })
            history = merged
            error = when {
                terminal == null && chats == null -> "Couldn’t refresh. Reconnect to your Mac."
                terminal == null -> "Couldn’t refresh terminal events."
                chats == null -> "Couldn’t refresh agent chats."
                else -> null
            }
            if (chats != null || terminal != null) {
                val expected = archiveSession
                withContext(Dispatchers.IO) {
                    val account = identity.session()
                    if (expected != null && expected == account.text("sessionId")) {
                        identity.storeFeed(account, feedArchive(merged, team))
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            error = "Couldn’t save the feed on this device."
        } finally {
            if (started == generation) {
                connecting = false
                refreshing = false
            }
        }
    }

    /** The daemon reads a whole tab. Before acknowledging, confirm the read still names
     * its latest visible notification on this connection, including after a reconnect. */
    suspend fun syncRead(read: Set<String>) {
        val link = live ?: return
        val target = mac ?: return
        val started = generation
        val wanted = feedReadTargets(posts, target, read)
        if (wanted.isEmpty()) return
        try {
            val sent = mutableSetOf<String>()
            link.withDaemon(target) { daemon ->
                val ledger = daemon.request("list-notifications", JSONObject().put("limit", 100))
                val latest = feedLedger(ledger.getJSONArray("notifications"))
                    .distinctBy { it.optInt("surface", -1) }
                for (entry in latest) {
                    val surface = entry.optInt("surface", -1)
                    val id = wanted[surface] ?: continue
                    if (id != "term-$target-${feedNotificationId(entry)}") continue
                    if (link.macId.value != target) return@withDaemon
                    if (!entry.optBoolean("acknowledged")) {
                        daemon.request("ack-tab-notifications", JSONObject().put("surface", surface))
                    }
                    sent += id
                }
            }
            if (generation == started && sent.isNotEmpty()) {
                history = history.map { if (it.id in sent) it.copy(acknowledged = true) else it }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (generation == started) error = "Couldn’t mark notifications as read on your Mac."
        }
    }

    suspend fun submit(post: FeedPost, input: FeedSubmission): Boolean {
        val id = post.id
        if (id in pending || post !in history) return false
        pending = pending + id
        failures.remove(id)
        val started = generation
        try {
            if (offline || !canOpen(post)) throw FeedRefusal("Reconnect to the Mac that posted this event.")
            val summary = when (input) {
                is FeedSubmission.Reply -> {
                    if (!post.takesReply || input.text.isBlank()) return false
                    val value = withContext(Dispatchers.Default) { feedAnswer("FEED_REPLY", input.text)?.text("value") }
                        ?: throw FeedRefusal("Enter a reply.")
                    if (started != generation || !canOpen(post)) return false
                    if (live != null) {
                        if (post.terminal) {
                            if (post.agentSession == null) throw FeedRefusal("Open the terminal to reply to this event.")
                            live.replyToFeedTerminal(post, value)
                        } else {
                            val attempt = attempts[id]?.takeIf { it.first == value }
                                ?: (value to UUID.randomUUID().toString()).also { attempts[id] = it }
                            live.agentPrompt(post.tabId, post.sourceMac, value, attempt.second)
                            attempts.remove(id)
                        }
                    }
                    if (generation != started) return false
                    replies[id] = replies[id].orEmpty() + value
                    return true
                }
                is FeedSubmission.Answers -> {
                    if (!post.needsYou || post.row.kind != AgentRowKind.QUESTION) return false
                    val labels = post.row.questions.map { question ->
                        val chosen = input.values[question.id]?.labels(question).orEmpty()
                        if (chosen.isEmpty()) throw FeedRefusal("Choose an answer to each question.")
                        "${question.header} · ${chosen.joinToString()}"
                    }
                    if (post.terminal) live?.answerTerminalAsk(post, input)
                    else live?.agentRespond(identity, post.tabId, post.sourceMac, post.row, true, input.values)
                    "You answered\n" + labels.joinToString("\n")
                }
                is FeedSubmission.Decision -> {
                    if (!post.acceptsDecision(input.action)) return false
                    val lasting = input.action == FeedAction.ALWAYS_ALLOW || input.action == FeedAction.ALWAYS_DENY
                    val allow = input.action == FeedAction.ALLOW || input.action == FeedAction.ALWAYS_ALLOW
                    val decline = input.action == FeedAction.DECLINE
                    val decision = withContext(Dispatchers.Default) {
                        feedAnswer(if (allow) "FEED_ALLOW" else "FEED_DENY")
                    }
                    if (decision?.opt("allow") != allow) return false
                    if (started != generation || !canOpen(post)) return false
                    if (post.terminal) live?.answerTerminalAsk(post, input)
                    else live?.agentRespond(identity, post.tabId, post.sourceMac, post.row, allow, lasting = lasting)
                    when {
                        allow && lasting -> "Allowed: Always allow"
                        allow -> "Allowed once"
                        decline -> "Declined"
                        else -> "Denied"
                    }
                }
            }
            if (generation != started) return false
            history = history.map { if (it.id == id) it.copy(row = it.row.copy(resolved = summary)) else it }
            return true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (reason: FeedRefusal) {
            if (started == generation) failures[id] = reason.message.orEmpty()
        } catch (_: Exception) {
            if (started == generation) failures[id] = "Couldn’t confirm delivery. Open the tab to check before retrying."
        } finally {
            pending = pending - id
        }
        return false
    }

    /** Execute an immutable notification action only after resolving its
     * opaque event against this team's current Feed. `submit` re-checks the
     * selected Mac, exact row, pending options and daemon state immediately
     * before writing. */
    suspend fun submitAction(token: String, action: FeedAction): Boolean {
        val post = feedEventPost(token, posts) ?: return false
        return submit(post, FeedSubmission.Decision(action))
    }

    /** Submit one signed single-choice notification answer. The index is only
     * a hint. The current row and daemon request are re-read by `submit`, and
     * any changed, reordered, or already-resolved question is rejected. */
    suspend fun submitQuestionOption(token: String, index: Int): Boolean {
        val post = feedEventPost(token, posts) ?: return false
        val question = post.row.questions.singleOrNull() ?: return false
        if (question.multiple || question.allowsOther) return false
        val choice = question.choices.getOrNull(index) ?: return false
        return submit(post, FeedSubmission.Answers(mapOf(
            question.id to AgentAnswer(choices = setOf(choice.id)),
        )))
    }
}

internal class FeedRefusal(message: String) : Exception(message)

private suspend fun <T> readPart(fetch: suspend () -> T): T? = try {
    fetch()
} catch (e: CancellationException) {
    currentCoroutineContext().ensureActive()
    null
} catch (_: Exception) { null }

/** Keep a working lane visible if a different service is unavailable on this Mac. */
private suspend fun loadFeed(
    link: LiveSession,
    mac: String,
    events: Map<String, JSONObject>,
): Pair<List<FeedPost>?, List<FeedPost>?> = coroutineScope {
    val places = FeedPlaces(mac, link.workspaces.value)
    val terminals = async {
        readPart {
            link.withDaemon(mac) { daemon ->
                val ledger = daemon.request("list-notifications", JSONObject().put("limit", 100))
                    .getJSONArray("notifications")
                val posts = terminalPosts(mac, places, ledger, events)
                // Only offer a lasting grant if this exact dialog has a lasting Yes row.
                // The send path independently checks the ledger and screen after the tap.
                val approvals = feedLedger(ledger).mapNotNull { entry ->
                    val id = feedNotificationId(entry) ?: return@mapNotNull null
                    val approval = entry.optJSONObject("approval") ?: return@mapNotNull null
                    "term-$mac-$id" to approval
                }.toMap()
                posts.map { post ->
                    val surface = post.tabId.toIntOrNull()
                    val approval = approvals[post.id]
                    if (!post.needsYou || post.row.kind != AgentRowKind.PERMISSION || surface == null || approval == null) {
                        return@map post
                    }
                    val screen = readPart {
                        daemon.request("read-screen", JSONObject().put("surface", surface)).text("text")
                    }
                    val offered = screen != null && terminalApprovalScreenShows(screen, approval) &&
                        terminalApprovalOffersAlways(screen)
                    post.copy(offersAlways = offered)
                }
            }
        }
    }
    val agents = async { readPart { link.readFeedChats(mac, places) } }
    return@coroutineScope terminals.await() to agents.await()
}
