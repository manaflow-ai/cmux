package dev.cmux.android

import android.text.format.DateUtils
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.text.Normalizer

internal data class AgentConfig(
    val harness: String = "",
    val model: String = "",
    val effort: String = "",
    val mode: String = "",
    val options: Map<String, String> = emptyMap(),
    val effortOptionId: String = "effort",
)

/** Offline demo defaults mirror the iOS empty-chat fixture before the first picker open. */
internal fun demoAgentPreset(
    harness: String?, model: String?, effort: String?, mode: String?,
): AgentConfig {
    fun String?.value(fallback: String) = this?.trim()?.takeIf { it.isNotEmpty() } ?: fallback
    return AgentConfig(
        harness.value("claude"), model.value("claude-opus-5-5"),
        effort.value("medium"), mode.value("default"),
    )
}

internal data class AgentListing(
    val id: String,
    val title: String,
    val harness: String,
    val cwd: String,
    val status: String,
    val archived: Boolean = false,
    val updatedAt: Long? = null,
    val lastPrompt: String = "",
    val unread: Boolean = false,
) {
    val active get() = status == "running" || status == "waiting"
    val folder: String get() = cwd.replaceFirst(Regex("^/Users/[^/]+(?=/|$)"), "~")
    val displayTitle get() = title.trim().ifEmpty { "New chat" }
    val subtitle: String get() = listOf(
        when (status) {
            "waiting" -> "Needs you"
            "running" -> "Working"
            else -> ""
        }, folder,
    ).filter(String::isNotEmpty).joinToString(" · ")
}

private fun JSONObject.field(key: String) = (opt(key) as? String).orEmpty()
private fun JSONArray?.objects() = if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it) }
private fun JSONArray.strings() = (0 until length()).mapNotNull { opt(it) as? String }
private fun String.bounded(limit: Int) = take(limit).dropLastWhile { it.isHighSurrogate() }

internal fun agentListing(row: JSONObject): AgentListing? {
    val id = row.field("sessionId")
    val harness = row.field("harness")
    val tags = row.optJSONObject("tags")
    if (id.isBlank() || harness.isBlank() || tags?.has("side") == true ||
        listOf("peer", "spawnedBy", "startedBy").any { row.field(it).isNotEmpty() }) return null
    val prompt = row.field("lastPrompt").bounded(500)
    return AgentListing(
        id, row.field("title").ifEmpty { prompt }.bounded(200), harness, row.field("cwd"),
        row.field("status").ifBlank { "idle" }, tags?.has("archived") == true || row.optBoolean("archived"),
        (row.opt("updatedAt") as? Number)?.toLong(), prompt, row.optBoolean("unread"),
    )
}

/** Only the most recently viewed directory is kept. The vault owns the sign-in boundary.
 * No raw sessions, search text, unread flags, live status or pagination cursors survive. */
internal object SavedAgentDirectory {
    private const val rowLimit = 100
    private const val byteLimit = 128 * 1024
    private fun String.validId(limit: Int = 256) = length in 1..limit && isNotBlank()

    fun encode(team: String, mac: String, rows: List<AgentListing>): JSONObject? {
        if (!team.validId() || !mac.validId()) return null
        val items = JSONArray()
        val result = JSONObject().put("version", 1).put("team", team).put("mac", mac).put("rows", items)
        var remaining = byteLimit - result.toString().toByteArray().size
        val seen = mutableSetOf<String>()
        for (row in rows) {
            if (items.length() >= rowLimit) break
            if (!row.id.validId() || !row.harness.validId(128) || !seen.add(row.id)) continue
            val item = JSONObject().put("id", row.id).put("title", row.displayTitle.bounded(200))
                .put("cwd", row.cwd.bounded(512)).put("harness", row.harness)
                .put("archived", row.archived).put("updatedAt", row.updatedAt)
            remaining -= item.toString().toByteArray().size + if (items.length() == 0) 0 else 1
            if (remaining < 0) break
            items.put(item)
        }
        return result
    }

    fun decode(team: String, mac: String, record: JSONObject?): List<AgentListing> {
        if (!team.validId() || !mac.validId() || record == null || record.opt("version") != 1 ||
            record.field("team") != team || record.field("mac") != mac) return emptyList()
        val items = record.optJSONArray("rows") ?: return emptyList()
        if (items.length() > rowLimit || record.toString().toByteArray().size > byteLimit) return emptyList()
        return items.objects().mapNotNull { row ->
            val id = row.field("id")
            val harness = row.field("harness")
            val title = row.field("title")
            val cwd = row.opt("cwd") as? String ?: return@mapNotNull null
            val archived = row.opt("archived") as? Boolean ?: return@mapNotNull null
            if (!id.validId() || !harness.validId(128) || !title.validId(200) || cwd.length > 512) return@mapNotNull null
            AgentListing(id, title, harness, cwd, "idle", archived, (row.opt("updatedAt") as? Number)?.toLong())
        }.distinctBy { it.id }
    }
}

internal data class AgentDirectoryPage(val rows: List<AgentListing>, val cursor: String?) {
    fun merging(page: AgentDirectoryPage, more: Boolean, hasLivePage: Boolean): AgentDirectoryPage {
        // Saved rows have no trusted cursor. A live first page always replaces them in full.
        val tail = if (more || !hasLivePage || page.cursor == null) -1
            else rows.indexOfFirst { it.id == page.rows.lastOrNull()?.id }
        val preserve = tail >= 0 && tail < rows.lastIndex
        val merged = when {
            more -> rows + page.rows
            preserve -> page.rows + rows.drop(tail + 1)
            else -> page.rows
        }
        return AgentDirectoryPage(merged.distinctBy { it.id }, if (preserve) cursor else page.cursor)
    }
}

private val accentMarks = Regex("\\p{M}+")
private fun String.foldedForChatList() = Normalizer.normalize(this, Normalizer.Form.NFD).replace(accentMarks, "").lowercase()

internal fun filterAgentListings(rows: List<AgentListing>, archived: Boolean, query: String): List<AgentListing> {
    val words = query.foldedForChatList().split(Regex("\\s+")).filter { it.isNotEmpty() }
    return rows.filter { row ->
        if (row.archived != archived) false
        else if (words.isEmpty()) true
        else {
            val haystack = listOf(row.displayTitle, row.cwd, row.harness, row.lastPrompt).joinToString("\n").foldedForChatList()
            words.all { it in haystack }
        }
    }
}

internal fun applyAgentUpdate(rows: List<AgentListing>, change: JSONObject): List<AgentListing> {
    val value = change.optJSONObject("session")
    val id = value?.field("sessionId").orEmpty().ifBlank { change.field("sessionId") }
    if (id.isBlank()) return rows
    if (change.field("kind") == "purged") return rows.filterNot { it.id == id }
    val updated = value?.let(::agentListing) ?: return rows
    val index = rows.indexOfFirst { it.id == id }
    if (index < 0) return listOf(updated) + rows
    val previous = rows[index]
    if (previous == updated || (previous.updatedAt != null && updated.updatedAt != null &&
            updated.updatedAt < previous.updatedAt)) return rows
    return rows.toMutableList().apply { set(index, updated) }
}

private const val demoArchived = "demo.agentChats.archived"
private const val demoStopped = "demo.agentChats.stopped"

private data class ChatFilterSnapshot(val archived: Boolean, val canStopAll: Boolean)
private enum class ChatFilterChoice { Chats, Archived, StopAll, Dismiss }

@Composable
private fun ChatFilter(archived: Boolean, canStopAll: Boolean, setArchived: (Boolean) -> Unit, stopAll: () -> Unit) {
    val palette = MaterialTheme.colorScheme
    var menu by remember { mutableStateOf<ChatFilterSnapshot?>(null) }
    // Freeze what the user sees while the watch updates the list, then use current targets on tap.
    val choose = rememberMenuAction<ChatFilterChoice> { choice ->
        val held = menu
        menu = null
        if (held != null) {
            when (choice) {
                ChatFilterChoice.Chats -> setArchived(false)
                ChatFilterChoice.Archived -> setArchived(true)
                ChatFilterChoice.StopAll -> if (held.canStopAll && canStopAll) stopAll()
                ChatFilterChoice.Dismiss -> Unit
            }
        }
    }
    Box {
        IconButton(
            onClick = { menu = ChatFilterSnapshot(archived, canStopAll) },
            modifier = Modifier.size(48.dp).testTag("agentChats.filter"),
            colors = if (archived) IconButtonDefaults.filledIconButtonColors() else IconButtonDefaults.iconButtonColors(),
        ) {
            Icon(Icons.Outlined.FilterList, stringResource(R.string.ios_workspaces_mobile_workspaces_filter))
        }
        DropdownMenu(expanded = menu != null, onDismissRequest = { choose(ChatFilterChoice.Dismiss) }) {
            menu?.let { held ->
                listOf(ChatFilterChoice.Chats, ChatFilterChoice.Archived).forEach { choice ->
                    val checked = held.archived == (choice == ChatFilterChoice.Archived)
                    DropdownMenuItem(
                        text = { Text(if (choice == ChatFilterChoice.Chats) "Chats" else "Archived") },
                        modifier = Modifier.semantics { selected = checked },
                        trailingIcon = { if (checked) Icon(Icons.Outlined.Check, null) },
                        onClick = { choose(choice) },
                    )
                }
                HorizontalDivider()
                DropdownMenuItem(
                    text = { Text("Stop All Agents") },
                    modifier = Modifier.testTag("agentChats.stopAll"),
                    trailingIcon = { Icon(Icons.Outlined.StopCircle, null) },
                    colors = MenuDefaults.itemColors(textColor = palette.error, trailingIconColor = palette.error),
                    enabled = held.canStopAll,
                    onClick = { choose(ChatFilterChoice.StopAll) },
                )
            }
        }
    }
}

private fun exampleChats(): List<AgentListing> {
    val now = System.currentTimeMillis()
    val folder = "~/Development/cmux"
    return listOf(
        AgentListing("agent", "Refactor transport layer", "claude", folder, "waiting", unread = true),
        AgentListing("agent-tools", "Review the dialer", "codex", folder, "idle"),
        AgentListing("agent-subagent", "Review the second attempt", "claude", folder, "idle"),
        AgentListing("agent-markdown", "Compare the two transports", "codex", folder, "idle"),
        AgentListing("agent-long", "Walk me through the frame format", "claude", folder, "idle"),
        AgentListing("agent-error", "Test the connection", "codex", folder, "idle"),
        AgentListing("agent-permission", "Run the Rust tests", "claude", folder, "waiting"),
    ).mapIndexed { index, row -> row.copy(updatedAt = now - (index + 1L) * 60_000L) }
}

@Composable
internal fun AgentDirectory(
    start: String,
    back: () -> Unit,
    select: (String) -> Unit,
    create: () -> Unit,
    openNewWorkspace: ((String) -> Unit)? = null,
    standalone: Boolean = false,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val device by live.macId.collectAsState()
    val team by live.teamId.collectAsState()
    val mac = if (demo) null else device
    key(demo, live, team, mac, start) {
        ChatList(start, demo, live, team, mac, back, select, create, openNewWorkspace, standalone)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChatList(
    start: String, demo: Boolean, live: LiveSession, team: String?, mac: String?, back: () -> Unit, select: (String) -> Unit,
    create: () -> Unit, openNewWorkspace: ((String) -> Unit)?, standalone: Boolean,
) {
    val palette = MaterialTheme.colorScheme
    val prefs = LocalPrefs.current
    val identity = LocalIdentity.current
    val scope = rememberCoroutineScope()
    var query by rememberSaveable { mutableStateOf("") }
    var archived by rememberSaveable { mutableStateOf(false) }
    var confirmation by remember { mutableStateOf<Set<String>?>(null) }
    var rows by remember { mutableStateOf<List<AgentListing>>(emptyList()) }
    var cursor by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf<String?>("initial") }
    var failed by remember { mutableStateOf(false) }
    var alert by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<String?>(null) }
    var demoShown by rememberSaveable { mutableIntStateOf(5) }
    var followGeneration by remember { mutableIntStateOf(0) }
    var following by remember { mutableStateOf(false) }
    var updates by remember { mutableStateOf(emptyList<JSONObject>()) }
    var account by remember { mutableStateOf<JSONObject?>(null) }
    var hasLivePage by remember { mutableStateOf(false) }
    val cachedOnly = !demo && !hasLivePage && rows.isNotEmpty()
    fun sameTarget() = !demo && !team.isNullOrBlank() && !mac.isNullOrBlank() &&
        team == live.teamId.value && mac == live.macId.value
    fun canStop() = busy == null && (demo || hasLivePage && sameTarget())
    fun activeIds() = rows.filter { it.active && !it.archived }.mapTo(linkedSetOf()) { it.id }

    // One collector serializes writes. A burst of watch changes keeps only the newest pending
    // snapshot, and a status-only change does not rewrite the encrypted presentation list.
    LaunchedEffect(account) {
        val owner = account ?: return@LaunchedEffect
        if (team == null || mac == null) return@LaunchedEffect
        var previous: String? = null
        snapshotFlow { if (hasLivePage) rows else null }.conflate().collect { snapshot ->
            if (snapshot == null || !sameTarget()) return@collect
            try {
                withContext(Dispatchers.IO) {
                    val saved = SavedAgentDirectory.encode(team, mac, snapshot) ?: return@withContext
                    val serialized = saved.toString()
                    if (serialized != previous && sameTarget()) {
                        identity.storeAgentChats(owner, saved)
                        previous = serialized
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // An unavailable vault must not interrupt the live list.
            }
        }
    }

    suspend fun load(more: Boolean = false, initial: Boolean = false) {
        if (busy != null && busy != "initial") return
        busy = if (more) "more" else "load"
        failed = false
        status = if (!demo && !hasLivePage && rows.isNotEmpty()) "Showing chats from earlier." else null
        try {
            if (demo) {
                if (initial && start == "agent-list-error") {
                    failed = true
                    return
                }
                if (start == "agent-list-empty") return
                val kept = prefs.getStringSet(demoArchived, emptySet()).orEmpty()
                val stopped = prefs.getStringSet(demoStopped, emptySet()).orEmpty()
                val chats = exampleChats()
                if (more) demoShown = chats.size
                rows = chats.take(demoShown).map { row ->
                    row.copy(archived = row.id in kept, status = if (row.id in stopped) "idle" else row.status)
                }
                cursor = if (demoShown < chats.size) demoShown.toString() else null
                if (initial) status = when (start) {
                    "agent-list-reconnecting" -> "Reconnecting to your Mac…"
                    "agent-list-offline" -> "Can’t reach your Mac. Showing chats from earlier."
                    "agent-list-refreshing" -> "Updating…"
                    else -> null
                }
            } else {
                if (mac == null) {
                    failed = true
                    return
                }
                val params = JSONObject().put("limit", 100)
                if (more) params.put("cursor", cursor ?: return)
                val reply = live.agentRequest("_acpmux/sessions", params, mac)
                val page = reply.getJSONArray("sessions").objects().mapNotNull(::agentListing)
                val next = reply.field("nextCursor").takeIf { it.isNotBlank() }
                val merged = AgentDirectoryPage(rows, cursor).merging(AgentDirectoryPage(page, next), more, hasLivePage)
                rows = merged.rows
                cursor = merged.cursor
                hasLivePage = true
                status = null
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (rows.isEmpty()) failed = true
            else if (more) alert = "Couldn’t load older chats. Try again."
            else status = "Can’t reach your Mac. Showing chats from earlier."
        } finally {
            busy = null
            if (updates.isNotEmpty()) {
                rows = updates.fold(rows, ::applyAgentUpdate)
                updates = emptyList()
            }
        }
    }

    fun archive(row: AgentListing) {
        if (busy != null || (!demo && !hasLivePage)) return
        scope.launch {
            busy = row.id
            try {
                val change = !row.archived
                val updated = if (demo) {
                    val current = prefs.getStringSet(demoArchived, emptySet()).orEmpty()
                    prefs.edit().putStringSet(demoArchived, if (change) current + row.id else current - row.id).apply()
                    row.copy(archived = change)
                } else {
                    val result = live.agentRequest("_acpmux/archive",
                        JSONObject().put("sessionId", row.id).put("archived", change), requireNotNull(mac))
                    agentListing(result)?.takeIf { it.id == row.id } ?: row.copy(archived = change)
                }
                rows = rows.map { if (it.id == updated.id) updated else it }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                alert = "Couldn’t update this chat. Try again."
            } finally {
                busy = null
            }
        }
    }

    LaunchedEffect(followGeneration) {
        if (demo || mac == null) {
            if (demo && start == "agent-list-loading") busy = "load" else load(initial = followGeneration == 0)
            return@LaunchedEffect
        }
        if (followGeneration == 0 && team != null && sameTarget()) {
            try {
                identity.cachedSession()?.let { owner ->
                    account = owner
                    val saved = withContext(Dispatchers.IO) {
                        SavedAgentDirectory.decode(team, mac, identity.readAgentChats(owner))
                    }
                    if (sameTarget() && saved.isNotEmpty() && !hasLivePage) {
                        rows = saved
                        status = "Showing chats from earlier."
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // No saved directory. The Mac can still supply a fresh first page.
            }
        }
        following = true
        var loaded = false
        try {
            live.withAgent(mac) { rpc ->
                // Ask for only one row on the watch. The list RPC owns pages and cursors.
                rpc.request("_acpmux/watch", JSONObject().put("enabled", true).put("limit", 1))
                withContext(Dispatchers.Main.immediate) { load(); loaded = true }
                while (true) {
                    val note = rpc.read()
                    val params = note.optJSONObject("params") ?: continue
                    when (note.field("method")) {
                        "_acpmux/session_changed" -> withContext(Dispatchers.Main.immediate) {
                            if (busy == "load" || busy == "more") updates = (updates + params).takeLast(500)
                            else rows = applyAgentUpdate(rows, params)
                        }
                        "_acpmux/harnesses_changed" -> withContext(Dispatchers.Main.immediate) {
                            // The same catalog backs New Agent and handoff. Refresh the visible
                            // directory without fabricating rows when a probe or profile changes.
                            if (busy == null) load()
                        }
                        "_acpmux/lagged" -> if (params.optInt("dropped") > 0) {
                            withContext(Dispatchers.Main.immediate) { load() }
                        }
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (!loaded) load()
            if (rows.isNotEmpty() && status == null) status = "Live updates paused. Pull to refresh."
        } finally {
            following = false
        }
    }
    fun refresh() {
        if (busy != null) return
        if (following) scope.launch { load() } else followGeneration++
    }
    confirmation?.let { confirmed ->
        val macName = if (demo) WorkspaceDemo.macs.first().name else
            live.macs.value.firstOrNull { it.id == mac && it.teamId == team }?.name?.takeIf { it.isNotBlank() } ?: "your Mac"
        AlertDialog(
            onDismissRequest = { confirmation = null },
            title = { Text(if (confirmed.size == 1) "Stop 1 agent on $macName?" else "Stop ${confirmed.size} agents on $macName?") },
            text = { Text("Each agent stops its current turn. Its chat stays.") },
            dismissButton = { TextButton(onClick = { confirmation = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
            confirmButton = {
                TextButton(onClick = {
                    confirmation = null
                    scope.launch {
                        if (!canStop()) return@launch
                        // Never include a new turn from another chat that appeared during confirmation.
                        val targets = activeIds().intersect(confirmed)
                        busy = "stop"
                        var stopped = 0
                        var refused = 0
                        var failures = 0
                        try {
                            if (demo) {
                                val previous = prefs.getStringSet(demoStopped, emptySet()).orEmpty()
                                prefs.edit().putStringSet(demoStopped, previous + targets).apply()
                                stopped = targets.size
                            } else {
                                for (id in targets) {
                                    if (!sameTarget()) return@launch
                                    if (rows.none { it.id == id && it.active && !it.archived }) continue
                                    try {
                                        live.agentRequest("session/cancel",
                                            JSONObject().put("sessionId", id), requireNotNull(mac))
                                        stopped++
                                    } catch (e: CancellationException) {
                                        throw e
                                    } catch (e: AgentRefusal) {
                                        if (e.reason == "remote.session_cancel_ownership") refused++ else failures++
                                    } catch (_: Exception) {
                                        failures++
                                    }
                                }
                            }
                        } finally {
                            busy = null
                        }
                        alert = buildString {
                            append(if (stopped == 1) "Stopped 1 agent." else "Stopped $stopped agents.")
                            if (refused == 1) append(" 1 started on the Mac keeps running. Stop it on the Mac.")
                            if (refused > 1) append(" $refused started on the Mac keep running. Stop them on the Mac.")
                            if (failures > 0) append(" Couldn't stop $failures.")
                        }
                        load()
                    }
                }) { Text("Stop All Agents", color = palette.error) }
            },
        )
    }
    alert?.let {
        AlertDialog(onDismissRequest = { alert = null }, text = { Text(it) },
            confirmButton = { TextButton(onClick = { alert = null }) { Text("OK") } })
    }

    Column(Modifier.fillMaxSize().background(palette.background).padding(horizontal = 16.dp)) {
        // AgentChatsScreen is pushed as its own navigation page on iOS. Its title is owned by
        // the navigation stack, so the standalone Android surface must not inherit the selected
        // workspace's conversation header or duplicate back/create controls.
        Row(
            Modifier.fillMaxWidth().then(if (standalone) Modifier.height(48.dp).testTag("agentChats.header") else Modifier),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (standalone) Spacer(Modifier.width(48.dp))
            else IconButton(back) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
            Text(if (archived) "Archived Chats" else "Agent Chats", Modifier.weight(1f),
                color = palette.onBackground, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                textAlign = if (standalone) TextAlign.Center else TextAlign.Start,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!standalone) IconButton(create, enabled = demo || mac != null) { Icon(Icons.Outlined.Add, "New chat") }
            ChatFilter(
                archived = archived,
                canStopAll = canStop() && rows.any { it.active && !it.archived },
                setArchived = { archived = it },
                stopAll = {
                    if (canStop()) confirmation = activeIds().takeIf { it.isNotEmpty() }
                },
            )
        }
        Row(Modifier.fillMaxWidth().padding(vertical = 8.dp).testTag("agentChats.search").clip(RoundedCornerShape(12.dp))
            .background(palette.surface).padding(horizontal = 10.dp).heightIn(min = 42.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Outlined.Search, null, tint = palette.onSurfaceVariant)
            BasicTextField(query, { query = it }, Modifier.weight(1f).padding(horizontal = 8.dp)
                .semantics { contentDescription = "Search chats" }, singleLine = true,
                cursorBrush = SolidColor(palette.primary), textStyle = TextStyle(color = palette.onSurface, fontSize = 17.sp),
                decorationBox = { inner ->
                    if (query.isEmpty()) Text("Search chats", color = palette.onSurfaceVariant, fontSize = 17.sp)
                    inner()
                })
            if (query.isNotEmpty()) IconButton({ query = "" }) { Icon(Icons.Outlined.Close, "Clear search") }
        }
        AgentDirectoryStatus(status, busy == "load" && rows.isNotEmpty(), standalone)
        val visible = remember(rows, archived, query) { filterAgentListings(rows, archived, query) }
        when {
            (busy == "load" || busy == "initial") && rows.isEmpty() -> Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
                CmuxSpinner(role = "page")
                Text("Loading chats…", Modifier.padding(top = 12.dp), color = palette.onSurfaceVariant)
            }
            failed -> Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
                Icon(Icons.Outlined.Warning, null, Modifier.size(36.dp), tint = palette.onSurfaceVariant)
                Text("Couldn’t load chats", fontWeight = FontWeight.SemiBold)
                Text(if (mac == null && !demo) "Not connected to the Mac." else "Check your connection to your Mac.",
                    color = palette.onSurfaceVariant)
                TextButton({ refresh() }) { Text("Try Again") }
            }
            else -> PullToRefreshBox(isRefreshing = busy == "load", onRefresh = { refresh() }) {
                LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = 12.dp)) {
                    if (visible.isEmpty()) item {
                        Column(Modifier.fillMaxWidth().padding(vertical = 42.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                            Icon(Icons.Outlined.Forum, null, Modifier.size(38.dp), tint = palette.onSurfaceVariant)
                            Text(when {
                                query.isNotBlank() -> "No Results"
                                archived -> "No Archived Chats"
                                else -> "No Agent Chats"
                            }, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                            Text(when {
                                query.isNotBlank() -> "Try another search."
                                archived -> "Chats you archive show here."
                                else -> "Chats you start on your Mac show here."
                            }, color = palette.onSurfaceVariant)
                        }
                    }
                    itemsIndexed(visible, key = { _, row -> row.id }) { index, row ->
                        val top = if (index == 0) 18.dp else 0.dp
                        val bottom = if (index == visible.lastIndex) 18.dp else 0.dp
                        Box(Modifier.testTag("agentChats.row.${row.id}").clip(RoundedCornerShape(top, top, bottom, bottom))) {
                            ChatListRow(row, busy == row.id, busy == null, !cachedOnly, { select(row.id) },
                                openNewWorkspace?.let { open -> { open(row.id) } }, { archive(row) })
                        }
                        if (index != visible.lastIndex) HorizontalDivider(Modifier.padding(start = 54.dp),
                            color = palette.onSurfaceVariant.copy(alpha = 0.22f))
                    }
                    if (cursor != null) item {
                        TextButton({ scope.launch { load(more = true) } }, enabled = busy == null) {
                            Text("Show Older Chats")
                            if (busy == "more") CmuxSpinner(Modifier.padding(start = 10.dp).size(18.dp), role = "button")
                        }
                        if (query.isNotBlank()) Text("Search covers the chats shown so far.", color = palette.onSurfaceVariant)
                    }
                }
            }
        }
    }
}

@Composable
private fun AgentDirectoryStatus(status: String?, refreshing: Boolean, standalone: Boolean) {
    // A quick read has no status line. Warnings always take precedence over the delayed notice.
    val waiting = status == "Updating…" || status == null && refreshing
    var showUpdate by remember(waiting) { mutableStateOf(false) }
    LaunchedEffect(waiting) {
        if (waiting) {
            delay(10_000)
            showUpdate = true
        }
    }
    val message = if (waiting) {
        if (!showUpdate) return
        "Updating…"
    } else status ?: return
    val tag = when (message) {
        "Updating…" -> "updating"
        "Reconnecting to your Mac…" -> "reconnecting"
        else -> "stale"
    }
    val toast: @Composable () -> Unit = {
        Surface(
            modifier = (if (standalone) Modifier.wrapContentWidth() else Modifier.fillMaxWidth())
                .testTag("agentChats.$tag").semantics { liveRegion = LiveRegionMode.Polite },
            color = MaterialTheme.colorScheme.surface,
            contentColor = MaterialTheme.colorScheme.onSurfaceVariant,
            shape = RoundedCornerShape(14.dp),
        ) {
            Row(Modifier.padding(horizontal = 12.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                if (tag == "stale") Icon(Icons.Outlined.Warning, null, Modifier.size(16.dp))
                else CmuxSpinner(Modifier.size(16.dp))
                Text(message, Modifier.padding(start = 8.dp), fontSize = 14.sp)
            }
        }
    }
    if (standalone) {
        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { toast() }
    } else {
        toast()
    }
}

internal data class AgentDirectoryMenu(
    val id: String, val archived: Boolean, val openNew: Boolean, val canArchive: Boolean,
) {
    val archiveLabel get() = if (archived) "Unarchive" else "Archive"
    fun matches(row: AgentListing) = id == row.id && archived == row.archived
}

private enum class ChatListChoice { Open, NewWorkspace, Archive, Dismiss }

@Composable
private fun ChatListRowMenu(menu: AgentDirectoryMenu?, choose: (ChatListChoice) -> Unit) {
    DropdownMenu(expanded = menu != null, onDismissRequest = { choose(ChatListChoice.Dismiss) }) {
        if (menu != null) {
            DropdownMenuItem(text = { Text("Open in This Workspace") }, onClick = { choose(ChatListChoice.Open) })
            if (menu.openNew) DropdownMenuItem(text = { Text("Open in New Workspace") },
                onClick = { choose(ChatListChoice.NewWorkspace) })
            DropdownMenuItem(text = { Text(menu.archiveLabel) }, enabled = menu.canArchive,
                onClick = { choose(ChatListChoice.Archive) })
        }
    }
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3Api::class)
@Composable
internal fun ChatListRow(
    row: AgentListing, busy: Boolean, enabled: Boolean, canArchive: Boolean, select: () -> Unit,
    openNew: (() -> Unit)?, archive: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    var menu by remember(row.id) { mutableStateOf<AgentDirectoryMenu?>(null) }
    val choose = rememberMenuAction<ChatListChoice> { choice ->
        val held = menu
        menu = null
        // Never turn a held Archive into Unarchive, or act on a stale cached chat.
        if (enabled && held != null && held.matches(row)) {
            when (choice) {
                ChatListChoice.Open -> select()
                ChatListChoice.NewWorkspace -> if (held.openNew) openNew?.invoke()
                ChatListChoice.Archive -> if (held.canArchive && canArchive) archive()
                ChatListChoice.Dismiss -> Unit
            }
        }
    }
    val large = LocalDensity.current.fontScale >= 1.4f
    val action = if (row.archived) "Unarchive" else "Archive"
    val currentArchive by rememberUpdatedState(archive)
    val swipe = rememberSwipeToDismissBoxState(confirmValueChange = {
        if (it == SwipeToDismissBoxValue.EndToStart) currentArchive()
        false
    })
    SwipeToDismissBox(state = swipe, enableDismissFromStartToEnd = false, enableDismissFromEndToStart = enabled && canArchive,
        backgroundContent = {
            Box(Modifier.fillMaxSize().background(palette.primary).padding(end = 14.dp), contentAlignment = Alignment.CenterEnd) {
                Text(action, color = palette.onPrimary)
            }
        }) {
        Row(Modifier.fillMaxWidth().background(palette.surface).combinedClickable(
            enabled = enabled, onClick = select, onLongClick = {
                menu = AgentDirectoryMenu(row.id, row.archived, openNew != null, canArchive)
            }, onLongClickLabel = "Chat actions",
        ).semantics(mergeDescendants = true) {
            if (enabled && canArchive) customActions = listOf(CustomAccessibilityAction(action) { archive(); true })
        }.padding(horizontal = 12.dp, vertical = 11.dp), verticalAlignment = if (large) Alignment.Top else Alignment.CenterVertically) {
            AgentAvatarMarkView(row.harness, 32.dp, Modifier.semantics { contentDescription = row.harness })
            Spacer(Modifier.width(12.dp))
            val age = row.updatedAt?.let { DateUtils.getRelativeTimeSpanString(it, System.currentTimeMillis(), 60_000L,
                DateUtils.FORMAT_ABBREV_RELATIVE).toString() }
            Column(Modifier.weight(1f)) {
                Text(row.displayTitle, fontSize = 17.sp, maxLines = if (large) 3 else 1, overflow = TextOverflow.Ellipsis,
                    fontWeight = if (row.unread) FontWeight.SemiBold else FontWeight.Normal, color = palette.onSurface)
                if (row.subtitle.isNotBlank()) Row(verticalAlignment = Alignment.CenterVertically) {
                    if (row.active) Box(Modifier.padding(end = 6.dp).size(6.dp)
                        .background(if (row.status == "waiting") Color(0xFFFF9F0A) else Color(0xFF34C759), CircleShape))
                    Text(row.subtitle, fontSize = 13.sp, maxLines = if (large) 2 else 1,
                        overflow = TextOverflow.Ellipsis, color = palette.onSurfaceVariant)
                }
                if (large && age != null) Text(age, fontSize = 13.sp, color = palette.onSurfaceVariant)
            }
            if (busy) CmuxSpinner(Modifier.size(18.dp))
            else if (!large && age != null) Text(age, Modifier.padding(start = 8.dp), fontSize = 13.sp,
                color = palette.onSurfaceVariant)
            ChatListRowMenu(menu, choose)
        }
    }
}

internal data class AgentMenuItem(val id: String, val title: String, val unavailableReason: String? = null) {
    val unavailable get() = unavailableReason != null
}

/** Presentation-only catalog cache for unbound chats. The Mac remains authoritative. */
internal object AgentCatalogCache {
    private const val maxTargets = 8
    private const val maxBytes = 128 * 1024
    private const val maxHarnesses = 32
    private const val maxModels = 64
    private const val maxChoices = 64

    fun scope(team: String?, mac: String?): String? {
        if (team.isNullOrBlank() || mac.isNullOrBlank() || team.length > 256 || mac.length > 256) return null
        return JSONArray().put(team).put(mac).toString()
    }

    fun archive(previous: JSONObject?, team: String, mac: String, value: JSONObject): JSONObject {
        val target = scope(team, mac) ?: return JSONObject()
        val result = JSONObject().put(target, value)
        previous?.keys()?.asSequence()?.filter { it != target }?.take(maxTargets - 1)?.forEach { key ->
            previous.optJSONObject(key)?.let { result.put(key, it) }
        }
        while (result.length() > maxTargets || result.toString().toByteArray().size > maxBytes * 2) {
            val last = result.keys().asSequence().lastOrNull() ?: break
            result.remove(last)
        }
        return result
    }

    fun encode(team: String, mac: String, menus: List<AgentHarnessMenu>): JSONObject? {
        if (scope(team, mac) == null) return null
        val result = JSONObject().put("version", 1).put("team", team).put("mac", mac)
        val harnesses = JSONArray()
        result.put("harnesses", harnesses)
        for (menu in menus.take(maxHarnesses)) {
            val row = JSONObject().put("id", menu.choice.id.bounded(256))
                .put("title", menu.choice.title.bounded(200))
            menu.choice.unavailableReason?.let { row.put("unavailable", it.bounded(160)) }
            row.put("preferredModel", menu.preferredModel.bounded(256))
                .put("preferredEffort", menu.preferredEffort.bounded(128))
                .put("effortOptionId", menu.effortOptionId.bounded(128))
            row.put("models", JSONArray(menu.models.take(maxModels).map { model ->
                JSONObject().put("id", model.choice.id.bounded(256)).put("title", model.choice.title.bounded(200))
                    .put("current", model.current).put("aliases", JSONArray(model.aliases.take(maxChoices).map { it.bounded(256) }))
                    .put("preferredEffort", model.preferredEffort.bounded(128))
                    .put("efforts", JSONArray(model.efforts.take(maxChoices).map(::menuChoice)))
                    .also { model.choice.unavailableReason?.let { reason -> it.put("unavailable", reason.bounded(160)) } }
            }))
            row.put("modes", JSONArray(menu.modes.take(maxChoices).map(::menuChoice)))
            row.put("efforts", JSONArray(menu.effortChoices.take(maxChoices).map(::menuChoice)))
            row.put("extras", JSONArray(menu.extras.take(maxChoices).map { extra ->
                JSONObject().put("id", extra.id.bounded(128)).put("title", extra.title.bounded(200))
                    .put("choices", JSONArray(extra.choices.take(maxChoices).map(::menuChoice)))
            }))
            harnesses.put(row)
            if (result.toString().toByteArray().size > maxBytes) {
                harnesses.remove(harnesses.length() - 1)
                break
            }
        }
        return result
    }

    private fun menuChoice(choice: AgentMenuItem) = JSONObject().put("id", choice.id.bounded(256))
        .put("title", choice.title.bounded(200)).apply {
            choice.unavailableReason?.let { put("unavailable", it.bounded(160)) }
        }

    fun decode(team: String, mac: String, value: JSONObject?): List<AgentHarnessMenu> {
        if (scope(team, mac) == null || value?.optInt("version", -1) != 1 || value.field("team") != team ||
            value.field("mac") != mac || value.toString().toByteArray().size > maxBytes) return emptyList()
        val rows = value.optJSONArray("harnesses") ?: return emptyList()
        if (rows.length() > maxHarnesses) return emptyList()
        return (0 until rows.length()).mapNotNull { decodeMenu(rows.optJSONObject(it)) }
    }

    private fun decodeMenu(row: JSONObject?): AgentHarnessMenu? {
        if (row == null) return null
        val id = row.field("id").takeIf { it.valid(256) } ?: return null
        val title = row.field("title").takeIf { it.valid(200) } ?: return null
        val choice = AgentMenuItem(id, title, row.optString("unavailable").takeIf { it.isNotBlank() })
        val models = decodeModels(row.optJSONArray("models"))
        val modes = decodeChoices(row.optJSONArray("modes"))
        val efforts = decodeChoices(row.optJSONArray("efforts"))
        val extrasArray = row.optJSONArray("extras") ?: JSONArray()
        if (extrasArray.length() > maxChoices) return null
        val extras = (0 until extrasArray.length()).mapNotNull { i ->
            val extra = extrasArray.optJSONObject(i) ?: return@mapNotNull null
            val eid = extra.field("id").takeIf { it.valid(128) } ?: return@mapNotNull null
            val etitle = extra.field("title").takeIf { it.valid(200) } ?: return@mapNotNull null
            AgentSettingMenu(eid, etitle, decodeChoices(extra.optJSONArray("choices")))
        }
        return AgentHarnessMenu(choice, models, row.field("preferredModel"), modes, extras,
            efforts, row.field("preferredEffort"), row.field("effortOptionId").ifBlank { "effort" })
    }

    private fun decodeModels(array: JSONArray?): List<AgentModelMenu> {
        if (array == null || array.length() > maxModels) return emptyList()
        return (0 until array.length()).mapNotNull { i ->
            val row = array.optJSONObject(i) ?: return@mapNotNull null
            val id = row.field("id").takeIf { it.valid(256) } ?: return@mapNotNull null
            val title = row.field("title").takeIf { it.valid(200) } ?: return@mapNotNull null
            AgentModelMenu(AgentMenuItem(id, title, row.optString("unavailable").takeIf { it.isNotBlank() }),
                decodeChoices(row.optJSONArray("efforts")), row.field("preferredEffort"),
                row.optJSONArray("aliases")?.strings()?.take(maxChoices).orEmpty(), row.optBoolean("current", true))
        }
    }

    private fun decodeChoices(array: JSONArray?): List<AgentMenuItem> {
        if (array == null || array.length() > maxChoices) return emptyList()
        return (0 until array.length()).mapNotNull { i ->
            val row = array.optJSONObject(i) ?: return@mapNotNull null
            val id = row.field("id").takeIf { it.valid(256) } ?: return@mapNotNull null
            val title = row.field("title").takeIf { it.valid(200) } ?: return@mapNotNull null
            AgentMenuItem(id, title, row.optString("unavailable").takeIf { it.isNotBlank() })
        }
    }

    private fun String.valid(limit: Int) = isNotBlank() && length <= limit
}

internal data class AgentModelMenu(
    val choice: AgentMenuItem,
    val efforts: List<AgentMenuItem> = emptyList(),
    val preferredEffort: String = "",
    val aliases: List<String> = emptyList(),
    val current: Boolean = true,
)
internal data class AgentSettingMenu(val id: String, val title: String, val choices: List<AgentMenuItem>)
internal data class AgentHarnessMenu(
    val choice: AgentMenuItem,
    val models: List<AgentModelMenu>,
    val preferredModel: String,
    val modes: List<AgentMenuItem>,
    val extras: List<AgentSettingMenu> = emptyList(),
    val effortChoices: List<AgentMenuItem> = emptyList(),
    val preferredEffort: String = "",
    val effortOptionId: String = "effort",
) {
    fun visibleModels(selected: String): List<AgentModelMenu> {
        val aliases = models.flatMap { it.aliases }.toSet()
        val releases = models.filter { it.choice.id != "default" && it.choice.id !in aliases }
        return releases.ifEmpty { models }.filter {
            it.current || it.choice.id == selected || selected in it.aliases
        }
    }

    fun normalize(config: AgentConfig): AgentConfig {
        val picks = if (config.harness == choice.id) config else AgentConfig(harness = choice.id)
        val modelId = picks.model.ifEmpty { preferredModel }
        val model = visibleModels(modelId).firstOrNull {
            !it.choice.unavailable && (it.choice.id == modelId || modelId in it.aliases)
        }
        val levels = model?.efforts.orEmpty().ifEmpty { effortChoices }
        val effort = listOf(picks.effort, preferredEffort, model?.preferredEffort.orEmpty())
            .firstOrNull { candidate -> levels.any { it.id == candidate } }.orEmpty()
        return picks.copy(
            model = model?.choice?.id ?: picks.model.takeIf { models.isEmpty() }.orEmpty(),
            effort = if (levels.isEmpty() && models.isEmpty()) picks.effort else effort,
            effortOptionId = if (levels.isEmpty() && models.isEmpty()) picks.effortOptionId else effortOptionId,
            mode = picks.mode.takeIf { value -> modes.isEmpty() || modes.any { it.id == value } }.orEmpty(),
            options = picks.options.filter { (id, value) -> extras.isEmpty() || extras.any { menu ->
                menu.id == id && menu.choices.any { it.id == value }
            } },
        )
    }
}

private fun settingTitle(id: String): String = if (id == "xhigh") "Extra high"
    else id.replace('_', ' ').replace('-', ' ').replaceFirstChar { it.uppercaseChar() }

private fun JSONObject.unavailable(): String? = when (val reason = opt("unavailable")) {
    null, false, JSONObject.NULL -> null
    is String -> reason
    is JSONObject -> reason.field("reason").ifBlank { reason.field("message") }
    else -> ""
}?.trim()?.bounded(160)?.ifBlank { "Unavailable" }

private fun JSONObject.menuItem(key: String): AgentMenuItem? {
    val id = field(key).ifEmpty { return null }
    return AgentMenuItem(id, field("name").ifBlank { settingTitle(id) })
}

/** Only presentation fields from the paired Mac. Never retain launcher commands or environment. */
internal fun agentMenus(harnessReply: JSONObject, modelReply: JSONObject?): List<AgentHarnessMenu> {
    val harnesses = harnessReply.getJSONObject("harnesses")
    val catalog = modelReply?.optJSONArray("harnesses").objects().associateBy { it.field("harness") }
    val defaultId = harnessReply.field("defaultHarness")
    return harnesses.keys().asSequence().mapNotNull { id ->
        val row = harnesses.optJSONObject(id) ?: return@mapNotNull null
        // The paired phone cannot express the Mac's hosted inference billing and
        // retention mode. Keep those destinations out of both fresh and saved
        // picker choices, while preserving ordinary and custom endpoints.
        if (row.field("kind") == "terminal" || row.optBoolean("pickerHidden") ||
            row.optBoolean("requiresInferenceMode")) return@mapNotNull null
        val start = row.optJSONObject("start")
        val report = row.optJSONObject("reported")
        val modes = report?.optJSONArray("modes").objects().mapNotNull { it.menuItem("id") }
        var efforts = emptyList<AgentMenuItem>()
        var effortId = "effort"
        val extras = mutableListOf<AgentSettingMenu>()
        for (setting in report?.optJSONArray("configOptions").objects()) {
            val key = setting.field("id")
            if (key.isBlank() || setting.field("type") !in setOf("", "select")) continue
            val category = setting.field("category")
            val choices = setting.optJSONArray("options").objects().flatMap { item ->
                item.optJSONArray("options")?.objects() ?: listOf(item)
            }.mapNotNull { it.menuItem("value") }.distinctBy { it.id }
            if (category == "thought_level" || key == "reasoning_effort" || key == "effort") {
                efforts = choices
                effortId = key
                continue
            }
            if (choices.size < 2 || key in setOf("session-recap", "prompt-suggestions", "model") ||
                category == "model" || (modes.isNotEmpty() && (key == "mode" || category == "mode")) ||
                (row.field("family") == "codex" && (key == "collaboration_mode" || category == "collaboration_mode"))) continue
            extras += AgentSettingMenu(key, setting.field("name").ifBlank { settingTitle(key) }, choices)
        }
        val entry = catalog[id]
        val current = entry?.optJSONArray("topModels")?.strings()
        val models = entry?.optJSONArray("models").objects().mapNotNull model@{ value ->
            val modelId = value.field("id").ifBlank { return@model null }
            val title = value.field("shortName").ifBlank { value.field("name") }.ifBlank { modelId }
            val levels = value.optJSONArray("efforts")?.strings().orEmpty().map { level ->
                efforts.firstOrNull { it.id == level } ?: AgentMenuItem(level, settingTitle(level))
            }
            AgentModelMenu(AgentMenuItem(modelId, title, value.unavailable()), levels,
                value.field("defaultEffort"), value.optJSONArray("aliases")?.strings().orEmpty(),
                current == null || modelId in current)
        }
        AgentHarnessMenu(
            AgentMenuItem(id, row.field("displayName").ifBlank { settingTitle(id) }, row.unavailable()),
            models, start?.field("model").orEmpty().ifBlank { row.field("model") }, modes, extras,
            efforts, start?.field("effort").orEmpty(), effortId,
        )
    }.sortedWith(compareBy<AgentHarnessMenu> { it.choice.id != defaultId }.thenBy { it.choice.title }).toList()
}

// Same choices as the iOS WorkspaceCreation debug catalog. No fallbacks in the live picker.
private fun exampleCatalog(): List<AgentHarnessMenu> {
    val levels = listOf("low", "medium", "high", "xhigh", "max").map { AgentMenuItem(it, settingTitle(it)) }
    val modes = listOf(AgentMenuItem("default", "Manual"), AgentMenuItem("acceptEdits", "Accept edits"),
        AgentMenuItem("plan", "Plan"), AgentMenuItem("bypassPermissions", "Bypass permissions"))
    return listOf(
        AgentHarnessMenu(AgentMenuItem("claude", "Claude Code"), listOf(
            AgentModelMenu(AgentMenuItem("claude-opus-5-5", "Opus 5.5"), levels, "high", listOf("opus")),
            AgentModelMenu(AgentMenuItem("claude-sonnet-5-5", "Sonnet 5.5"), levels, "high", listOf("sonnet")),
            AgentModelMenu(AgentMenuItem("claude-haiku-5-5", "Haiku 5.5")),
        ), "opus", modes),
        AgentHarnessMenu(AgentMenuItem("claude-cr", "Claude Code Router"), listOf(
            AgentModelMenu(AgentMenuItem("gpt-5.5", "GPT-5.5"), levels.take(3), "medium"),
            AgentModelMenu(AgentMenuItem("kimi-k2", "Kimi K2")),
        ), "gpt-5.5", modes),
        AgentHarnessMenu(AgentMenuItem("codex", "Codex"),
            listOf(AgentModelMenu(AgentMenuItem("gpt-6-astra", "GPT-6 Astra"), levels.take(3), "medium")),
            "gpt-6-astra", listOf(AgentMenuItem("ask", "Ask"), AgentMenuItem("agent", "Agent"),
                AgentMenuItem("agent-full-access", "Agent (full access)"))),
    )
}

@Composable
internal fun AgentPicker(
    config: AgentConfig, commit: (AgentConfig) -> Unit, dismiss: () -> Unit,
    fork: ((AgentConfig) -> Unit)? = null,
    canSwitchAgent: Boolean = true,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val device by live.macId.collectAsState()
    val team = live.teamId.collectAsState().value
    val mac = if (demo) null else device
    val identity = LocalIdentity.current
    key(demo, live, team, mac) {
        var menus by remember { mutableStateOf<List<AgentHarnessMenu>?>(if (demo) exampleCatalog() else null) }
        var attempt by remember { mutableIntStateOf(0) }
        var failed by remember { mutableStateOf(false) }
        var picks by remember(config) { mutableStateOf(config) }
        LaunchedEffect(attempt) {
            if (demo) return@LaunchedEffect
            failed = false
            // Pin the archive to the session that requested the catalog. Retiring that
            // session invalidates both reads and writes, even with the same Mac selected.
            val owner = try {
                identity.cachedSession()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) { null }
            if (menus == null && owner != null && team != null && mac != null) {
                try {
                    val saved = AgentCatalogCache.scope(team, mac)?.let { identity.loadAgentCatalogs(owner)?.optJSONObject(it) }
                    val restored = withContext(Dispatchers.Default) { AgentCatalogCache.decode(team, mac, saved) }
                    if (restored.isNotEmpty()) menus = restored
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // A missing vault record leaves the Mac request authoritative.
                }
            }
            try {
                requireNotNull(mac)
                val fresh = coroutineScope {
                    val models = async {
                        try {
                            live.agentRequest("_acpmux/models", macId = mac)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (_: Exception) { null }
                    }
                    agentMenus(live.agentRequest("_acpmux/harnesses", macId = mac), models.await())
                }
                if (team != live.teamId.value || mac != live.macId.value) return@LaunchedEffect
                menus = fresh
                if (owner != null && team != null) {
                    try {
                        withContext(Dispatchers.IO) {
                            AgentCatalogCache.encode(team, mac, fresh)?.let { value ->
                                val previous = identity.loadAgentCatalogs(owner)
                                identity.storeAgentCatalogs(owner, AgentCatalogCache.archive(previous, team, mac, value))
                            }
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        // A cache failure never prevents the live picker from opening.
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                failed = true
            }
        }
        val options = menus.orEmpty().filter { canSwitchAgent || it.choice.id == config.harness }
            .sortedBy { it.choice.id != config.harness }
        val harness = options.firstOrNull { it.choice.id == picks.harness && !it.choice.unavailable }
            ?: options.firstOrNull { picks.harness.isBlank() && !it.choice.unavailable }
        val current = harness?.normalize(picks)
        AlertDialog(
            onDismissRequest = dismiss,
            title = { Text("Agent settings", fontWeight = FontWeight.SemiBold) },
            text = {
                when {
                    failed && menus.isNullOrEmpty() -> Text(if (mac == null) "Connect to your Mac to choose a model." else "Couldn’t load agents from your Mac.")
                    menus == null -> Row(verticalAlignment = Alignment.CenterVertically) {
                        CmuxSpinner(Modifier.size(20.dp))
                        Text("Loading agents…", Modifier.padding(start = 10.dp))
                    }
                    options.isEmpty() -> Text("No agents are set up in cmux on this Mac.")
                    else -> LazyColumn(Modifier.fillMaxWidth().heightIn(max = 470.dp)) {
                        if (failed) item {
                            Text("Showing saved choices. Reconnect to refresh.", style = MaterialTheme.typography.bodySmall)
                        }
                        if (fork != null) item {
                            TextButton(onClick = { fork(config) }) { Text("Fork Conversation…") }
                        }
                        item {
                            PickerPart("Agent", options.map { it.choice }, current?.harness.orEmpty(),
                                originalHarness = if (fork == null) null else config.harness.ifBlank { options.first().choice.id },
                            ) { id ->
                                if (id != current?.harness) picks = AgentConfig(harness = id)
                            }
                        }
                        if (harness != null && current != null) {
                            val models = harness.visibleModels(current.model)
                            val levels = models.firstOrNull { it.choice.id == current.model }?.efforts.orEmpty()
                                .ifEmpty { harness.effortChoices }
                            item {
                                PickerPart("Model", models.map { it.choice }, current.model) { id ->
                                    picks = current.copy(model = id)
                                }
                                PickerPart("Effort", levels, current.effort) { picks = current.copy(effort = it) }
                                PickerPart("Mode", harness.modes, current.mode) { picks = current.copy(mode = it) }
                                for (option in harness.extras) {
                                    PickerPart(option.title, option.choices, current.options[option.id].orEmpty()) {
                                        picks = current.copy(options = current.options + (option.id to it))
                                    }
                                }
                            }
                        }
                    }
                }
            },
            dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
            confirmButton = {
                if (failed) TextButton({ attempt++ }) { Text("Try Again") }
                else TextButton({ current?.let(commit) }, enabled = current != null) { Text("Done") }
            },
        )
    }
}

@Composable
private fun PickerPart(
    title: String, choices: List<AgentMenuItem>, selection: String,
    originalHarness: String? = null, choose: (String) -> Unit,
) {
    if (choices.isEmpty()) return
    val palette = MaterialTheme.colorScheme
    Text(title, Modifier.padding(top = 12.dp, bottom = 4.dp), color = palette.onSurfaceVariant,
        fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
    choices.forEach { item ->
        Surface(
            onClick = { choose(item.id) }, enabled = !item.unavailable,
            color = Color.Transparent,
            modifier = Modifier.fillMaxWidth().semantics { selected = selection == item.id },
        ) {
            Row(Modifier.heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(item.title, Modifier.weight(1f), fontSize = 16.sp,
                    color = if (item.unavailable) palette.onSurfaceVariant else palette.onSurface)
                when {
                    item.unavailable -> Text(item.unavailableReason.orEmpty(), fontSize = 12.sp,
                        color = palette.onSurfaceVariant, modifier = Modifier.weight(1f))
                    item.id == selection -> Icon(Icons.Outlined.Check, "Selected", tint = palette.primary)
                    originalHarness != null && item.id != originalHarness -> Text("Opens a new chat", fontSize = 12.sp,
                        color = palette.onSurfaceVariant, modifier = Modifier.weight(1f))
                }
            }
        }
    }
}
