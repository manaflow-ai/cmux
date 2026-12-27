package dev.cmux.android

import android.content.SharedPreferences
import android.os.SystemClock
import androidx.compose.runtime.*
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.ChiefOrder
import uniffi.cmux_mobile_link_ffi.OutboxPlan
import uniffi.cmux_mobile_link_ffi.OutboxRow
import uniffi.cmux_mobile_link_ffi.SendFailure
import uniffi.cmux_mobile_link_ffi.SendOutbox
import uniffi.cmux_mobile_link_ffi.Step
import uniffi.cmux_mobile_link_ffi.retryDelayMs

internal enum class ChiefState { LOADING, READY, EMPTY, OFFLINE, FAILED }

/** UI and I/O for a single scoped conversation. The same Rust objects that
 * drive iOS decide revision gaps, retries, expiry and pending deliveries. */
internal class ChiefSession(
    val demo: Boolean,
    scene: String,
    val macId: String?,
    conversation: String?,
    private val live: LiveSession,
    private val identity: IdentityService,
    private val prefs: SharedPreferences,
    private val scope: CoroutineScope,
    private val agentId: String? = null,
) {
    private var id by mutableStateOf(conversation)
    val primary = conversation == null
    private var peerId = if (primary) "agent_mux" else homePeerId(agentId, null)
    private fun projected(row: JSONObject) = chiefBubble(row, peerId)
    val client = ChiefMac()
    val media = ChiefMediaChannel(live, macId)
    var rows by mutableStateOf(if (demo) ChiefSamples.thread(scene) else emptyList())
        private set
    var state by mutableStateOf(when {
        !demo && macId == null -> ChiefState.OFFLINE
        !demo || scene == "chief-loading" -> ChiefState.LOADING
        scene == "chief-offline" -> ChiefState.OFFLINE
        scene == "chief-empty" -> ChiefState.EMPTY
        scene == "chief-error" -> ChiefState.FAILED
        else -> ChiefState.READY
    })
    var notice by mutableStateOf<String?>(null)
    var typing by mutableStateOf(false)
    var stream by mutableStateOf(if (demo && scene == "chief-streaming") "Checking the latest test results…" else "")
    var engine by mutableStateOf(if (demo) ChiefSamples.engine else ChiefEngine())
    var busy by mutableStateOf(false)
    var peerRead by mutableLongStateOf(
        if (demo) rows.firstOrNull { it.id == "thanks" }?.seq ?: 0L else 0L
    )
    var hasOlder by mutableStateOf(false)
    var hasNewer by mutableStateOf(false)
    var extent by mutableStateOf(ChiefExtent())
        private set
    private var anchor: Long? = null
    fun anchor(seq: Long?) { anchor = seq }
    private var cursor: ULong = 0uL
    private var outbox: SendOutbox? = null
    private var order: ChiefOrder? = null
    private val held = mutableMapOf<ULong, JSONObject>()
    private var typingExpiry: Job? = null
    private var demoReply: Job? = null
    private var editingExpiry: Job? = null
    private var editing = false
    private var wake: Job? = null
    private val drafts = mutableMapOf<String, ChiefDraft>()
    private val providers = mutableMapOf<String, String>()
    private val startedAt = mutableMapOf<String, Long>()
    private val attempts = mutableMapOf<String, Job>()
    // Local delete-for-me tombstones. They prevent a late snapshot or event from
    // resurrecting rows deleted on this device, while never sending a remote delete.
    private val deletedMessageIDs = mutableSetOf<String>()
    private val deletedClientIDs = mutableSetOf<String>()
    private val listener = Mutex()
    private var history: ChiefHistory? = null
    private var historyWrite: Job? = null
    // Every archive write carries this token. A cancelled coroutine may already
    // be inside the NonCancellable vault write, so the archive rejects older
    // tokens instead of allowing a stale snapshot to resurrect a delete.
    private var historyRevision = 0L

    init {
        if (demo && scene == "chief-typing") scheduleDemoTypingFixture()
    }

    /** Mirrors ChiefMockBackend's receipt, typing and answer phases without
     * changing any live protocol path. Each phase checks that its row remains
     * current, so a stop or retract cannot append a stale answer. */
    private fun scheduleDemoTypingFixture() {
        demoReply?.cancel()
        val id = rows.lastOrNull { it.id == "status" }?.id ?: return
        demoReply = scope.launch {
            delay(700)
            val current = rows.lastOrNull { it.id == id } ?: return@launch
            if (!current.mine || current.retracted) return@launch
            rows = rows.map { row -> if (row.id == id) row.copy(readAt = chiefTime()) else row }
            peerRead = current.seq ?: peerRead
            delay(400)
            if (rows.lastOrNull { it.id == id }?.retracted == true) return@launch
            typing = true
        }
    }

    private fun scheduleDemoRetry(pending: ChiefBubble) {
        demoReply?.cancel()
        demoReply = scope.launch {
            delay(700)
            val current = rows.firstOrNull { it.id == pending.id } ?: return@launch
            if (!current.mine || current.retracted) return@launch
            rows = rows.map { row -> if (row.id == pending.id) row.copy(readAt = chiefTime()) else row }
            peerRead = maxOf(peerRead, current.seq ?: 0L)
            delay(400)
            if (rows.firstOrNull { it.id == pending.id }?.retracted == true) return@launch
            typing = true
            delay(900)
            if (rows.firstOrNull { it.id == pending.id }?.retracted == true) return@launch
            val next = rows.maxOfOrNull { it.seq ?: 0L }?.plus(1) ?: 1L
            rows = rows + ChiefBubble(
                id = "demo-answer-${pending.clientId ?: pending.id}",
                body = "Got it. I’ll take care of that.",
                time = chiefTime(), seq = next, replyTo = pending.id,
            )
            typing = false
        }
    }
    private class PreparedPage(
        val before: Long,
        val read: Deferred<Pair<List<ChiefBubble>, Boolean>?>,
    )
    private var prepared: PreparedPage? = null
    private var generation = 0
    private fun resetPaging() {
        generation++
        prepared?.read?.cancel()
        prepared = null
    }
    private var storage: ChiefPendingStore? = null
    private var previouslyLinked by mutableStateOf(false)
    var visible by mutableStateOf(false)
    // Use a monotonic clock with a wall-time origin. This lets Rust account
    // for time already spent waiting across process death or a phone reboot.
    private val bootEpoch = System.currentTimeMillis() - SystemClock.elapsedRealtime()
    private fun now() = (bootEpoch + SystemClock.elapsedRealtime()).coerceAtLeast(0).toULong()
    val conversationId get() = id
    /** Main Chief replies that arrived while another root tab was visible. */
    val tabBadge: Int
        get() = chiefUnreadReplyCount(rows, peerRead, muted = prefs.getBoolean(muteKey, false))
    private val consentKey = if (demo) "chief.demo.agreements" else "chief.agreements"
    private var agreements by mutableStateOf(
        if (demo && scene == "chief-consent") emptySet()
        else prefs.getStringSet(consentKey, null)?.toSet()
    )
    val agreed get() = agreements?.containsAll(engine.consentScope) ?: demo
    fun grantConsent() {
        agreements = agreements.orEmpty() + engine.consentScope
        prefs.edit().putStringSet(consentKey, agreements).apply()
    }
    fun withdrawConsent() {
        agreements = emptySet()
        prefs.edit().putStringSet(consentKey, emptySet()).apply()
    }
    private fun permitted(provider: String) = engine.consentKey == provider &&
        prefs.getStringSet(consentKey, emptySet()).orEmpty().containsAll(engine.consentScope)

    val canSend get() = state in setOf(ChiefState.READY, ChiefState.EMPTY)
    val canQueue get() = canSend || !demo && previouslyLinked && state == ChiefState.OFFLINE && outbox != null
    val readKey get() = "chief.read.$demo.$macId.$id"
    val muteKey get() = "chief.mute.$demo.$macId.$id"

    suspend fun listen() = listener.withLock {
        if (demo || macId == null) return@withLock
        follow(macId)
    }

    private suspend fun follow(macId: String) {
        val box = SendOutbox()
        outbox = box
        var failures = 0u
        try {
            try {
                val archive = ChiefHistory(identity, identity.session(), macId)
                history = archive
                if (rows.isEmpty()) archive.load(id)?.let { page ->
                    id = page.id
                    // Restore device-local tombstones before exposing cached
                    // rows. They survive a process restart and filter every
                    // later snapshot/event just as iOS does.
                    deletedMessageIDs += page.deleted
                    historyRevision = maxOf(historyRevision, page.revision)
                    // Only count the opened page in the scroll bar. Cached
                    // pages enter its range when the reader reaches them.
                    rows = page.rows.filterNot { it.id in deletedMessageIDs }
                        .takeLast(CHIEF_PAGE_ROWS)
                    hasOlder = (rows.firstOrNull()?.seq ?: 0L) > 1
                    extent = extent.include(rows)
                }
                id?.let { target ->
                    val store = ChiefPendingStore(identity, identity.session(), macId, target)
                    storage = store
                    restore(store, box)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // A damaged local cache must never prevent a fresh snapshot.
            }
            while (currentCoroutineContext().isActive) {
                try {
                    order = ChiefOrder()
                    client.run(live, macId, ready = {
                        val cells = client.request("conversation-list").optJSONArray("conversations")
                        val expected = id
                        id = if (expected == null) chiefId(cells) ?: throw ChiefRefusal()
                        else {
                            val summary = cells.chiefObjects().firstOrNull { it.text("id") == expected }
                                ?: throw ChiefRefusal()
                            if (!primary) peerId = homePeerId(agentId, summary)
                            expected
                        }
                        client.request("subscribe")
                        val store = ChiefPendingStore(identity, identity.session(), macId, requireNotNull(id))
                        storage = store
                        refreshEngine()
                        media.enable()
                        snapshot()
                        restore(store, box)
                        previouslyLinked = true
                        failures = 0u
                        apply(box.connected(true, now()))
                    }, event = { event(it, shown = false) },
                        visible = { visible }, onShown = { event(it, shown = true) }, onHeldCheck = ::checkHeld)
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: ChiefRefusal) {
                    state = ChiefState.FAILED
                    return
                } catch (_: Exception) {
                    state = ChiefState.OFFLINE
                } finally {
                    resetPaging()
                    typingExpiry?.cancel()
                    editingExpiry?.cancel()
                    editing = false
                    typing = false
                    held.clear()
                    order?.close()
                    order = null
                    attempts.values.toList().forEach { it.cancel() }
                    attempts.clear()
                    apply(box.connected(false, now()))
                    withContext(NonCancellable) { runCatching { media.close() } }
                }
                failures++
                delay(retryDelayMs(failures).toLong())
            }
        } finally {
            wake?.cancel()
            outbox = null
            box.close()
        }
    }

    private suspend fun snapshot() {
        val page = client.request("conversation-snapshot", JSONObject().put("conversation", id).put("tail", 50))
        val summary = page.getJSONObject("conversation")
        check(summary.getString("id") == id)
        cursor = summary.optLong("rev").coerceAtLeast(0).toULong()
        peerRead = summary.optJSONObject("read_cursors")?.optLong(peerId) ?: 0
        val items = page.optJSONArray("messages").chiefObjects().mapNotNull(::projected)
        resetPaging()
        rows = chiefSnapshotRows(rows, items)
        merge(items)
        hasOlder = (rows.firstOrNull()?.seq ?: 0) > 1
        state = if (rows.isEmpty()) ChiefState.EMPTY else ChiefState.READY
    }

    private suspend fun refreshEngine() {
        try {
            engine = ChiefEngine.read(client.control("chief.engine.get"))
        } catch (_: ChiefRefusal) {
            engine = ChiefEngine()
        }
    }

    private suspend fun event(line: JSONObject, shown: Boolean) {
        val event = line.text("event")
        if (event == "chief-profile-changed" && line.has("avatar")) {
            engine = engine.copy(avatar = chiefAvatar(line.text("avatar")))
        }
        if (line.text("conversation") != id) return
        when (event) {
            "conversation-typing" -> if (line.text("participant") == peerId) {
                typingExpiry?.cancel()
                val on = line.optBoolean("on")
                if (on) typing = true
                // A lost typing-off signal expires. A normal stop leaves enough
                // time for the incoming reply to replace the dots in one frame.
                typingExpiry = scope.launch {
                    delay(if (on) 15_000L else 700L)
                    typing = false
                }
            }
            "conversation-changed" -> {
                val sequence = order ?: return
                val rev = line.optLong("rev").coerceAtLeast(0).toULong()
                when (sequence.offer(cursor, shown, rev, now())) {
                    Step.DROP -> return
                    Step.RESYNC -> snapshot()
                    Step.HOLD -> {
                        // Keep only the JSON bodies here. Rust alone decides
                        // which revision can be shown, and when a gap expires.
                        held[rev] = line.getJSONObject("change")
                        if (held.size == 1) client.checkHeldLater()
                        if (held.size > 256) throw IOException("Chief needs a new snapshot")
                        return
                    }
                    Step.APPLY -> {
                        applyChange(line.getJSONObject("change"))
                        cursor = rev
                    }
                }
                drainHeld(sequence)
            }
        }
    }

    private suspend fun checkHeld() {
        val sequence = order ?: return
        if (held.isEmpty()) return
        if (sequence.overdue(cursor, now())) {
            snapshot()
            drainHeld(sequence)
        } else client.checkHeldLater()
    }

    private fun drainHeld(sequence: ChiefOrder) {
        while (true) {
            val rev = sequence.next(cursor, now()) ?: break
            val change = held.remove(rev) ?: throw IOException("Chief revision unavailable")
            applyChange(change)
            cursor = rev
        }
        held.keys.removeAll { it <= cursor }
        if (held.isNotEmpty()) client.checkHeldLater()
    }

    private fun applyChange(change: JSONObject) {
        when (change.optString("kind")) {
            "message", "message-updated" -> projected(change.getJSONObject("message"))?.let {
                merge(listOf(it))
                state = ChiefState.READY
                if (!it.mine && change.optString("kind") == "message") {
                    typingExpiry?.cancel()
                    typing = false
                    val mac = macId
                    val thread = id
                    if (!visible && mac != null && thread != null && !prefs.getBoolean(muteKey, false)) {
                        postChiefNotification(identity.app, prefs, mac, thread, it.id, it.body, ChiefNoticeSource(this, live, it.id))
                    }
                }
            }
            "read-cursor" -> if (change.text("participant") == peerId) {
                peerRead = maxOf(peerRead, change.optLong("seq"))
            }
        }
    }

    private fun merge(incoming: List<ChiefBubble>, older: Boolean = false) {
        val safeIncoming = incoming.filterNot { it.id in deletedMessageIDs || it.clientId in deletedClientIDs }
        val ids = safeIncoming.map { it.id }.toSet()
        val acknowledged = safeIncoming.filter { it.mine }.mapNotNull { it.clientId }.toSet()
        val completed = acknowledged.intersect(drafts.keys)
        completed.forEach {
            outbox?.delivered(it)
            drafts.remove(it)
            providers.remove(it)
            startedAt.remove(it)
            attempts.remove(it)?.cancel()
        }
        if (completed.isNotEmpty()) action { storage?.remove(completed) }
        val ordered = (rows.filterNot { it.id in ids || it.clientId in acknowledged } + safeIncoming)
            .filterNot { it.id in deletedMessageIDs || it.clientId in deletedClientIDs }
            .distinctBy { it.id }.sortedBy { it.seq ?: Long.MAX_VALUE }
        extent = extent.include(ordered)
        rows = chiefWindow(ordered, anchor, older)
        hasNewer = (rows.asReversed().firstNotNullOfOrNull { it.seq } ?: 0L) < extent.newest
        hasOlder = (rows.firstOrNull()?.seq ?: 0L) > 1
        if (hasNewer) return
        val target = id ?: return
        val archive = history ?: return
        val snapshot = rows
        historyWrite?.cancel()
        val revision = ++historyRevision
        val deletedSnapshot = deletedMessageIDs.toSet()
        historyWrite = scope.launch {
            // Consecutive change events write one bounded window.
            delay(200)
            try {
                archive.save(target, primary, snapshot, deleted = deletedSnapshot, revision = revision)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // Never fail a delivery because offline history could not be cached.
            }
        }
    }

    private fun action(block: suspend () -> Unit) {
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                block()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                notice = "Couldn’t confirm this change with your Mac. Try again."
            }
        }
    }

    private suspend fun olderFromMac(before: Long): List<ChiefBubble> {
        val response = client.request("conversation-history", JSONObject().put("conversation", id)
            .put("before_seq", before).put("limit", CHIEF_PAGE_ROWS))
        return response.getJSONArray("messages").chiefObjects().mapNotNull(::projected)
            .filter { (it.seq ?: before) < before }
    }

    // One read per boundary. Starting it early never moves the reader or
    // changes the indicator. A failed speculative read retries only at the top.
    fun prepareOlder() {
        val before = rows.firstOrNull()?.seq ?: return
        if (demo || !hasOlder || busy || prepared?.before == before) return
        prepared?.read?.cancel()
        prepared = PreparedPage(before, scope.async {
            try {
                val cached = history?.load(id)?.rows?.let { chiefCachedOlder(it, before) }
                if (cached != null) cached to true
                else if (canSend) olderFromMac(before) to false else null
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
        })
    }

    fun older() {
        val before = rows.firstOrNull()?.seq ?: return
        if (demo || !hasOlder || busy) return
        prepareOlder()
        val pendingPage = prepared ?: return
        val active = generation
        busy = true
        action {
            try {
                val page = pendingPage.read.await()
                if (active != generation || rows.firstOrNull()?.seq != before) return@action
                if (prepared === pendingPage) prepared = null
                val items = page?.first ?: olderFromMac(before)
                if (active != generation || rows.firstOrNull()?.seq != before) return@action
                merge(items, older = true)
                hasOlder = items.isNotEmpty() && (rows.firstOrNull()?.seq ?: 0L) > 1
                if (page?.second == true && canSend) refreshOlder(items, before, active)
            } finally {
                busy = false
            }
        }
    }

    private fun refreshOlder(cached: List<ChiefBubble>, before: Long, active: Int) {
        scope.launch {
            try {
                val actual = olderFromMac(before)
                if (generation != active) return@launch
                // A live edit or unsend that landed while this read was in
                // flight always wins over its earlier server copy.
                val kept = cached.associateBy { it.id }
                val current = rows.associateBy { it.id }
                val changes = actual.filter { item ->
                    val previous = kept[item.id]
                    previous != null && current[item.id] === previous && item != previous
                }
                if (changes.isNotEmpty()) merge(changes)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // The reader can keep using the page from this device.
            }
        }
    }

    fun newer(latest: Boolean = false) {
        val after = rows.asReversed().firstNotNullOfOrNull { it.seq } ?: return
        if (demo || !hasNewer || busy || !canSend) return
        val active = generation
        busy = true
        action {
            try {
                val end = if (latest) extent.newest else minOf(extent.newest, after + CHIEF_PAGE_ROWS)
                val page = client.request("conversation-history",
                    JSONObject().put("conversation", id).put("before_seq", end + 1).put("limit", CHIEF_PAGE_ROWS))
                val items = page.optJSONArray("messages").chiefObjects().mapNotNull(::projected)
                if (generation != active || items.isEmpty()) return@action
                if (latest) rows = rows.filter { it.seq == null }
                anchor = null
                merge(items)
            } finally {
                busy = false
            }
        }
    }

    fun retryDemo() {
        if (!demo) return
        rows = ChiefSamples.thread("chief")
        state = ChiefState.READY
    }

    fun send(draft: ChiefDraft): Boolean {
        if (!canQueue || !demo && (!agreed || outbox == null)) return false
        if (draft.text.isBlank() && draft.localUris.isEmpty() && draft.retryParts == null) return false
        if (draft.client in drafts || drafts.size >= 100 || draft.text.toByteArray().size > 256 * 1024) {
            notice = "This message won’t fit in the outbox. Keep it here until there’s room."
            return false
        }
        val pending = if (demo && draft.retryParts == null) {
            draft.pending().copy(seq = (rows.mapNotNull { it.seq }.maxOrNull() ?: 0L) + 1L, createdAtMs = now().toLong())
        } else draft.pending()
        rows = rows + pending
        if (canSend) state = ChiefState.READY
        if (demo) {
            if (draft.retryParts != null) scheduleDemoRetry(pending)
            return true
        }
        drafts[draft.client] = draft
        providers[draft.client] = engine.consentKey
        startedAt[draft.client] = now().toLong()
        apply(outbox?.sending(draft.client, now()))
        transmit(draft)
        return true
    }

    private suspend fun restore(store: ChiefPendingStore, box: SendOutbox) {
        val acknowledged = rows.filter { it.seq != null && it.mine }.mapNotNull { it.clientId }.toSet()
        val saved = store.load()
        val completed = saved.map { it.draft.client }.intersect(acknowledged)
        if (completed.isNotEmpty()) store.remove(completed)
        for (entry in saved) {
            val draft = entry.draft
            val key = draft.client
            if (key in acknowledged || box.row(key) != null) continue
            drafts[key] = draft
            providers[key] = entry.provider
            startedAt[key] = entry.sentAt
            if (rows.none { it.clientId == key }) rows = rows + draft.pending()
            box.sending(key, entry.sentAt.coerceAtLeast(0).toULong())
            val failure = if (entry.failed || entry.sentAt > now().toLong()) SendFailure("backend", "-32000", "Not Delivered")
                else SendFailure("link", "restored", "Waiting for Mac")
            apply(box.failed(key, failure, now()))
        }
    }

    private fun transmit(draft: ChiefDraft) {
        val destination = id ?: return
        val box = outbox ?: return
        val key = draft.client
        if (key in attempts || key !in drafts) return
        val sending = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val provider = providers.getValue(key)
                fun validate() {
                    check(key in drafts && outbox === box && live.macId.value == macId && permitted(provider))
                }
                validate()
                val store = requireNotNull(storage)
                store.save(ChiefPending(draft, provider, false, startedAt.getValue(key)))
                validate()
                if (!canSend) throw IOException()
                val attachments = draft.localUris.map { uri ->
                    uploadChiefMedia({ method, params ->
                        withContext(Dispatchers.Main.immediate) {
                            validate()
                            media.request(method, params)
                        }
                    }, identity.app, destination, uri)
                }
                validate()
                val reply = mutate(draft.operation(attachments.firstOrNull(), attachments.drop(1)), draft.client)
                val message = reply.optJSONObject("change")?.optJSONObject("message")?.let(::projected)
                    ?: throw IOException()
                if (!message.mine || message.clientId != null && message.clientId != key) throw IOException()
                merge(listOf(message.copy(clientId = key)))
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (e: Exception) {
                if (box !== outbox) return@launch
                val reason = if (e is IOException) SendFailure("link", "closed", "Waiting for Mac")
                    else SendFailure("backend", "-32000", "Not Delivered")
                apply(box.failed(draft.client, reason, now()))
            } finally {
                if (attempts[key] === coroutineContext[Job]) attempts.remove(key)
            }
        }
        attempts[key] = sending
        sending.start()
    }

    private fun apply(plan: OutboxPlan?) {
        if (plan == null) return
        for (change in plan.changes) {
            val label = when (change.row) {
                is OutboxRow.Sending -> null
                is OutboxRow.Waiting -> {
                    val name = live.macs.value.firstOrNull { it.id == macId }?.name ?: "Mac"
                    "Waiting for $name…"
                }
                else -> "Not Delivered"
            }
            if (label == "Not Delivered") {
                val draft = drafts[change.clientId]
                val provider = providers[change.clientId]
                val sentAt = startedAt[change.clientId]
                if (draft != null && provider != null && sentAt != null) {
                    action { storage?.save(ChiefPending(draft, provider, true, sentAt)) }
                }
            }
            rows = rows.map { if (it.clientId == change.clientId && it.seq == null)
                it.copy(delivery = label, retry = label == "Not Delivered") else it }
        }
        plan.send.mapNotNull { drafts[it] }.forEach(::transmit)
        wake?.cancel()
        wake = plan.wakeAtMs?.let { due ->
            scope.launch {
                delay((due.toLong() - now().toLong()).coerceAtLeast(1))
                apply(outbox?.tick(now()))
            }
        }
    }

    fun retry(row: ChiefBubble) {
        if (demo) {
            rows = rows.map { if (it.id == row.id) it.copy(delivery = null, retry = false) else it }
            return
        }
        val draft = drafts[row.clientId] ?: return
        if (!permitted(providers[draft.client].orEmpty())) {
            notice = "AI services changed. Review the message and send it again."
            return
        }
        startedAt[draft.client] = now().toLong()
        apply(outbox?.sending(draft.client, now()))
        transmit(draft)
    }

    private suspend fun mutate(op: JSONObject, key: String = UUID.randomUUID().toString()) =
        client.request("conversation-op", JSONObject().put("conversation", id)
            .put("idempotency_key", key).put("op", op))

    fun read(seq: Long) {
        if (demo || !canSend || !prefs.getBoolean(readKey, true)) return
        action { mutate(JSONObject().put("kind", "read_cursor.set").put("seq", seq)) }
    }

    fun noteEditing(on: Boolean) {
        if (demo) return
        editingExpiry?.cancel()
        editingExpiry = if (on) scope.launch {
            delay(5_000L)
            noteEditing(false)
        } else null
        if (editing == on) return
        editing = on
        scope.launch { signalTyping(on) }
    }

    private suspend fun signalTyping(on: Boolean) {
        if (demo || !canSend) return
        try {
            client.request("conversation-typing", JSONObject().put("conversation", id).put("on", on))
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            // The peer expires typing independently. A transient loss is not a send failure.
        }
    }

    private val editingRows = mutableSetOf<String>()
    /** Whether the current server copy can be edited from a menu. */
    fun canEdit(row: ChiefBubble): Boolean = chiefCanEdit(row, now().toLong())

    /** Only confirmed messages have a two-minute Undo Send window. */
    fun canUnsend(row: ChiefBubble): Boolean =
        chiefCanUnsend(row, now().toLong())

    /** Validate the current server copy again before sending an edit. */
    fun edit(row: ChiefBubble, text: String) {
        val clean = text.trim()
        if (clean.isEmpty() || clean == row.body || clean.toByteArray().size > 256 * 1024) return
        val current = rows.firstOrNull { it.id == row.id } ?: return
        if (current.body != row.body || current.editCount != row.editCount || !canEdit(current) || !editingRows.add(current.id)) return
        if (demo) {
            rows = rows.map { item ->
                if (item.id == current.id) item.copy(body = clean, editedAtMs = now().toLong(), editCount = item.editCount + 1)
                else item
            }
            editingRows.remove(current.id)
            return
        }
        action {
            try {
                val latest = rows.firstOrNull { it.id == current.id }
                if (latest != current || !canEdit(current)) return@action
                val parts = JSONArray().put(JSONObject().put("type", "text").put("text", clean))
                val result = mutate(JSONObject().put("kind", "message.edit")
                    .put("message_id", current.id).put("parts", parts))
                val updated = result.optJSONObject("change")?.optJSONObject("message")?.let(::projected)
                check(updated != null && updated.id == current.id && updated.mine &&
                    !updated.retracted && updated.body == clean)
                merge(listOf(updated))
            } finally {
                editingRows.remove(current.id)
            }
        }
    }

    /** Delete for me. This mirrors ConversationStore.deleteLocally: it removes
     * rows from this device, drops pending outbox entries, and records tombstones.
     * It never emits message.retract or any other remote operation. */
    fun deleteLocally(rowIDs: Set<String>) {
        val doomed = rows.filter { it.id in rowIDs }
        if (doomed.isEmpty()) return
        val clients = doomed.mapNotNull { it.clientId }.toSet()
        doomed.forEach { row ->
            deletedMessageIDs += row.id
            row.clientId?.let { deletedClientIDs += it }
            row.clientId?.let { client ->
                drafts.remove(client)
                providers.remove(client)
                startedAt.remove(client)
                attempts.remove(client)?.cancel()
                if (row.seq == null) outbox?.dropped(client)
            }
        }
        resetPaging()
        rows = rows.filterNot { it.id in rowIDs }
        hasOlder = (rows.firstOrNull()?.seq ?: 0L) > 1
        hasNewer = (rows.asReversed().firstNotNullOfOrNull { it.seq } ?: 0L) < extent.newest
        if (demo) {
            demoReply?.cancel()
            typing = false
        }
        if (clients.isNotEmpty()) action { storage?.remove(clients) }
        val archive = history
        val target = id
        if (archive != null && target != null) {
            // Cancel the debounce and publish the tombstones immediately. The
            // revision prevents a save already inside the vault from winning
            // after this delete.
            historyWrite?.cancel()
            val revision = ++historyRevision
            val deletedSnapshot = deletedMessageIDs.toSet()
            val visible = rows
            action { archive.save(target, primary, visible, deleted = deletedSnapshot, revision = revision) }
        }
    }

    fun retract(row: ChiefBubble) {
        if (!row.mine || row.retracted || rows.none { it.id == row.id && it.seq == row.seq && !it.retracted }) return
        // Keep the existing local removal path for a pending outbox row. A
        // server row must pass the same two-minute permission as iOS.
        if (row.seq != null && !canUnsend(row)) return
        if (demo || row.seq == null) {
            if (demo) {
                demoReply?.cancel()
                typing = false
            }
            rows = rows.filterNot { it.id == row.id }
            row.clientId?.let {
                drafts.remove(it)
                providers.remove(it)
                startedAt.remove(it)
                attempts.remove(it)?.cancel()
                outbox?.dropped(it)
                action { storage?.remove(setOf(it)) }
            }
        } else action {
            val result = mutate(JSONObject().put("kind", "message.retract").put("message_id", row.id))
            val updated = projected(result.getJSONObject("change").getJSONObject("message"))
            check(updated != null && updated.id == row.id && updated.retracted)
            merge(listOf(updated))
        }
    }

    val answers = mutableStateMapOf<String, String>()

    fun answer(message: ChiefBubble, question: ChiefQuestion, choices: Map<String, AgentAnswer>) {
        val mac = macId ?: return
        val conversation = id ?: return
        val key = "${message.id}#${question.index}"
        if (demo || !canSend || answers[key] !in setOf(null, "Not sent")) return
        if (rows.none { it.id == message.id && question in it.pendingQuestions }) return
        answers[key] = "Sending…"
        action {
            var sent = false
            try {
                val answer = question.answer(choices)
                val approval = identity.chiefApproval(mac, conversation, message.id, question.index, answer)
                if (rows.none { it.id == message.id && question in it.pendingQuestions }) {
                    answers[key] = "Question closed"
                    return@action
                }
                val op = JSONObject().put("kind", "question.answer").put("message_id", message.id)
                    .put("part_index", question.index).put("answer", answer)
                sent = true
                val result = client.request("conversation-op", JSONObject().put("conversation", conversation)
                    .put("idempotency_key", UUID.randomUUID().toString()).put("op", op).put("approval", approval))
                val changed = projected(result.getJSONObject("change").getJSONObject("message"))
                check(changed != null && changed.id == message.id)
                merge(listOf(changed))
                answers[key] = "Sent"
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                answers[key] = if (sent && error !is ChiefRefusal) "Unconfirmed" else "Not sent"
            }
        }
    }

    fun checkAnswer(message: ChiefBubble, question: ChiefQuestion) {
        val key = "${message.id}#${question.index}"
        if (demo || answers[key] != "Unconfirmed") return
        answers[key] = "Checking…"
        action {
            try {
                val response = client.request("conversation-snapshot", JSONObject().put("conversation", id).put("tail", 50))
                val updated = response.optJSONArray("messages").chiefObjects()
                    .firstOrNull { it.text("id") == message.id }?.let(::projected)
                if (updated != null) {
                    merge(listOf(updated))
                    answers[key] = if (question in updated.pendingQuestions) "Not sent" else "Question closed"
                } else answers[key] = "Unconfirmed"
            } finally {
                if (answers[key] == "Checking…") answers[key] = "Unconfirmed"
            }
        }
    }

    fun stop() {
        if (demo) { demoReply?.cancel(); typing = false; stream = ""; return }
        action {
            val response = client.control("chief.stop", changes = true)
            if (response.optBoolean("stopped")) typing = false
            else notice = "Chief has already finished."
        }
    }

    fun setHarness(name: String) {
        if (demo) { engine = engine.copy(harness = name); return }
        action {
            val response = client.control("chief.engine.set", JSONObject().put("harness", name), changes = true)
            engine = ChiefEngine.read(response)
        }
    }
}
