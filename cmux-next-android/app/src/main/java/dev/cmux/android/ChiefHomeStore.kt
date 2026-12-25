package dev.cmux.android

import android.content.SharedPreferences
import androidx.compose.runtime.*
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

private fun sampleInbox(): List<HomeConversation> {
    val now = Instant.now()
    return listOf(
        HomeConversation("main", "Chief", "Heads up: Claude in cmux is asking to run a command.", "Main · MacBook Pro",
            pinned = true, chief = true, main = true, activity = now.minusSeconds(60)),
        HomeConversation("build", "Build", "Tests passed on both platforms.", "MacBook Pro",
            pinned = true, unread = true, unreadCount = 1, chief = true, activity = now.minusSeconds(180)),
        HomeConversation("design", "Design", "Review the latest changes.", "MacBook Pro",
            pinned = true, working = true, chief = true, activity = now.minusSeconds(240)),
        HomeConversation("review", "Review", "Which transport should be the default on cellular?", "MacBook Pro",
            unread = true, markedUnread = true, chief = true, activity = now.minusSeconds(660)),
        HomeConversation("docs", "Documentation", "The release notes are ready.", "MacBook Pro",
            chief = true, muted = true, activity = now.minusSeconds(90000)),
        HomeConversation("design-team", "Design team", "Can you check the workspace layout?",
            activity = now.minusSeconds(172800)),
    )
}

/** MacHomeFeed.seedNewMessageRows, including two Chiefs with the same name. */
private fun sampleChiefDirectory(): List<HomeConversation> {
    val now = Instant.now()
    fun chief(id: String, name: String, preview: String, minutes: Long) = HomeConversation(
        id, name, preview, if (id == "main") "Main · Aziz’s Mac Studio" else "Aziz’s Mac Studio",
        chief = true, main = id == "main", activity = now.minusSeconds(minutes * 60),
    )
    return listOf(
        chief("main", "Chief", "The nightly is green. Two flaky tests were retried.", 4),
        chief("conv-builder", "Builder", "I opened the release branch and bumped the version.", 52),
        chief("conv-reviewer", "Reviewer", "Three PRs are waiting for your review.", 60L * 26),
        chief("conv-builder-2", "Builder", "Nightly packaging is done.", 60L * 50),
        HomeConversation("conv-infra", "Infra", "Lawrence: the mini fleet is back up."),
        HomeConversation("conv-design", "Design", "New tab bar mocks are in the folder."),
    )
}

internal fun chiefSampleRows(scene: String): List<HomeConversation> = when (scene) {
    "chief-home-empty", "chief-home-loading", "chief-home-error" -> emptyList()
    "chief", "chief-menu", "chief-compose", "chief-compose-picked", "chief-compose-invalid",
    "chief-compose-agent", "chief-compose-picker", "chief-compose-multiple" -> sampleChiefDirectory()
    "chief-compose-many" -> buildList {
        val rows = sampleChiefDirectory()
        add(rows.first())
        add(HomeConversation("demo-atlas", "Atlas", detail = "Cloud", chief = true))
        for (index in 1..26) {
            add(HomeConversation("conv-chief-$index", "Chief $index", "Standing by.", "Aziz’s Mac Studio", chief = true))
        }
        addAll(rows.drop(1))
    }
    else -> sampleInbox()
}

/** The New Message demo lists agent tab titles, while the standard Android
 * workspace samples show their task titles. Reuse each tab id so choosing a
 * contact opens the actual demo tab and consumes the draft only there. */
internal fun newMessageSampleWorkspaces(): List<WsItem> {
    val tabs = mapOf(
        "cmux-agent" to "Claude", "web-agent" to "Codex", "ios-agent" to "Claude",
        "fleet-agent" to "Claude", "ghostty-agent" to "Codex",
    )
    val rows = WorkspaceDemo.items.map { row ->
        row.copy(tabs = row.tabs.map { tab -> tabs[tab.id]?.let { tab.copy(title = it, harness = it.lowercase()) } ?: tab })
    }
    val zed = WsItem("zed", "zed", "book", "MacBook Pro", listOf(
        WsTab("zed-agent", "Claude", "agent", harness = "claude"), WsTab("zed-terminal", "cargo build", "terminal"),
    ), active = "zed-agent", task = "Port the tab strip", branch = "cmux-fork", age = "2h", offline = true)
    return rows + zed
}

/** Keep an in-memory first window only for this account, team and Mac. */
internal class HomeWindow {
    var rows: List<HomeConversation> = emptyList()
        private set

    fun keep(current: List<HomeConversation>) { rows = current.take(20) }
}

/** The hide marker is the Mac's original activity timestamp, including fractional
 * seconds. A row without a timestamp reappears on its first dated update. */
internal data class HomeHidden(val stamps: Map<String, Instant> = emptyMap()) {
    fun hiding(row: HomeConversation) = HomeHidden(stamps + (row.id to (row.activity ?: Instant.MIN)))

    fun visible(rows: List<HomeConversation>): List<HomeConversation> =
        if (stamps.isEmpty()) rows else rows.filter { row ->
            val hiddenAt = stamps[row.id]
            hiddenAt == null || (row.activity ?: Instant.MIN) > hiddenAt
        }

    fun write(owner: JSONObject, key: String) {
        if (stamps.isEmpty()) owner.remove(key)
        else owner.put(key, JSONObject().apply {
            for ((id, stamp) in stamps) put(id, stamp.toString())
        })
        check(owner.toString().toByteArray(Charsets.UTF_8).size <= 2 * 1024 * 1024)
    }

    companion object {
        fun key(team: String, mac: String) = JSONArray().put("hidden").put(team).put(mac).toString()

        fun read(owner: JSONObject?, key: String): HomeHidden {
            val record = owner?.optJSONObject(key) ?: return HomeHidden()
            return HomeHidden(buildMap {
                for (id in record.keys()) {
                    val raw = record.opt(id) as? String ?: continue
                    val stamp = runCatching { Instant.parse(raw) }.getOrNull() ?: continue
                    put(id, stamp)
                }
            })
        }
    }
}

/** Like MacHomeFeed, each instance belongs to one Mac. Nothing from a previous
 * Mac, a different account or a demo is ever published to another instance. */
internal class ChiefHomeStore(
    private val live: LiveSession,
    private val mac: String?,
    private val macName: String?,
    private val prefs: SharedPreferences,
    private val demo: Boolean,
    private val scene: String,
    private val cache: HomeWindow,
    private val identity: IdentityService,
    private val team: String,
) {
    private val client = ChiefMac()
    private val writes = Mutex()
    private var mainId: String? = null
    private var account: JSONObject? = null
    private var hidden by mutableStateOf(HomeHidden())
    var rows by mutableStateOf(emptyList<HomeConversation>())
        private set
    val visibleRows by derivedStateOf { hidden.visible(rows) }
    var loading by mutableStateOf(true)
        private set
    var notice by mutableStateOf<String?>(null)
        private set
    var saving by mutableStateOf(false)
        private set

    suspend fun listen() {
        if (demo) {
            rows = chiefSampleRows(scene)
            loading = scene == "chief-home-loading"
            notice = when (scene) {
                "chief-home-error" -> "Couldn’t load conversations."
                "chief-home-offline" -> "Your Mac isn’t connected."
                else -> null
            }
            return
        }
        if (mac == null) {
            loading = false
            notice = "Connect your Mac to see conversations."
            return
        }
        try {
            val owner = JSONObject().put("sessionId", identity.session().getString("sessionId"))
            account = owner
            hidden = withContext(Dispatchers.IO) {
                ChiefPendingStore.gate.withLock {
                    HomeHidden.read(identity.loadChief(owner), HomeHidden.key(team, mac))
                }
            }
            rows = cache.rows
            coroutineScope {
                // One pending refresh even when many changes arrive while a read is in progress.
                val updates = Channel<Unit>(Channel.CONFLATED)
                val reader = launch {
                    for (ignored in updates) writes.withLock {
                        relist()
                        readRows()
                    }
                }
                try {
                    client.run(live, mac, ready = {
                        // Scope the channel before reading any conversation or subscribing.
                        relist()
                        client.request("subscribe")
                        writes.withLock { readRows(first = true) }
                    }, event = { item ->
                        when (item.optString("event")) {
                            "conversation-changed", "conversation-typing",
                            "conversation-inbox-changed", "overflow" -> updates.trySend(Unit)
                        }
                    })
                } finally {
                    updates.close()
                    reader.cancel()
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: ChiefRefusal) {
            notice = "Your Mac couldn’t open the conversation list."
        } catch (_: Exception) {
            notice = "Your Mac isn’t connected."
        } finally {
            loading = false
        }
    }

    /** Local visibility only. Never alter a conversation, its read cursor or
     * its availability to New Message when the user hides it from the list. */
    suspend fun setHidden(row: HomeConversation?) {
        if (saving) return
        saving = true
        try {
            fun updated(current: HomeHidden) = if (row == null) HomeHidden() else current.hiding(row)
            hidden = if (demo) updated(hidden) else {
                val owner = requireNotNull(account)
                val key = HomeHidden.key(team, requireNotNull(mac))
                withContext(Dispatchers.IO) {
                    ChiefPendingStore.gate.withLock {
                        val archive = identity.loadChief(owner) ?: JSONObject()
                        val next = updated(HomeHidden.read(archive, key))
                        next.write(archive, key)
                        identity.storeChief(owner, archive)
                        next
                    }
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            notice = "Couldn’t save the hidden conversations on this device."
        } finally {
            saving = false
        }
    }

    private suspend fun relist(): JSONArray {
        val summaries = client.request("conversation-list").getJSONArray("conversations")
        mainId = chiefId(summaries)
        return summaries
    }

    private suspend fun readRows(first: Boolean = false) {
        val args = JSONObject().put("owners", JSONArray().put("local"))
        val page = if (first) {
            try {
                client.request("home-inbox", JSONObject(args.toString()).put("limit", 20))
            } catch (_: ChiefRefusal) {
                // A host without windowed reads accepts the original list request.
                client.request("home-inbox", args)
            }
        } else client.request("home-inbox", args)
        rows = withContext(Dispatchers.Default) {
            homeRows(page, mainId, macName) { id -> prefs.getBoolean("chief.mute.false.$mac.$id", false) }
        }
        cache.keep(rows)
        loading = false
        if (first && page.optInt("total") > rows.size) readRows()
    }

    suspend fun pin(row: HomeConversation) = edit {
        if (demo) {
            val rest = rows.filterNot { it.id == row.id }
            rows = rest.filter { it.pinned } + row.copy(pinned = !row.pinned) + rest.filterNot { it.pinned }
        } else {
            val op = JSONObject().put("kind", "inbox.pin").put("pinned", !row.pinned)
            if (!row.pinned) op.put("position", System.currentTimeMillis())
            inboxOp(row, op)
        }
    }

    suspend fun toggleRead(row: HomeConversation) = edit {
        if (demo) {
            rows = rows.map {
                if (it.id != row.id) it else it.copy(unread = !it.unread, markedUnread = !it.unread, unreadCount = 0)
            }
        } else {
            if (!row.unread || row.markedUnread) {
                inboxOp(row, JSONObject().put("kind", "inbox.mark_unread").put("unread", !row.unread))
            }
            if (row.unreadCount > 0) {
                val seq = relist().chiefObjects().first { it.optString("id") == row.id }.getLong("last_seq")
                if (seq > 0L) {
                    client.request("conversation-op", JSONObject().put("conversation", row.id)
                        .put("idempotency_key", UUID.randomUUID().toString())
                        .put("op", JSONObject().put("kind", "read_cursor.set").put("seq", seq)))
                }
            }
        }
    }

    private suspend fun inboxOp(row: HomeConversation, op: JSONObject) {
        client.request("conversation-inbox-op", JSONObject().put("conversation", row.id).put("op", op))
    }

    private suspend fun edit(change: suspend () -> Unit) {
        if (saving || loading || notice != null) return
        saving = true
        try {
            writes.withLock {
                change()
                if (!demo) readRows()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            notice = "Couldn’t update this conversation. Refresh to see the latest."
        } finally {
            saving = false
        }
    }
}
