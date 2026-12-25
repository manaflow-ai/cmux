package dev.cmux.android

import androidx.compose.runtime.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withContext

internal val LocalAgentWorkspace = staticCompositionLocalOf<String?> { null }
internal val LocalWorkspaceMac = staticCompositionLocalOf<String?> { null }

internal data class WorkspaceBrowserKey(
    val mac: String, val workspace: String, val generation: String?, val surface: String,
)

internal fun WsItem.browserKey(surface: String) = WorkspaceBrowserKey(macId, id, generation, surface)

internal class WorkspaceSource(val team: String, val demo: Boolean) {
    internal var chiefDraft: Pair<String, String>? = null
    var rows by mutableStateOf(if (demo) WorkspaceDemo.items else emptyList())
    var macs by mutableStateOf(if (demo) WorkspaceDemo.macs else emptyList())
    var groups by mutableStateOf(emptyList<String>())
    var loading by mutableStateOf(!demo)
    var failed by mutableStateOf(false)
    var knownMacs by mutableStateOf(emptySet<String>())
    var savedDemo: List<WsItem>? = null
    val history = WorkspaceHistory(demo)
    val selectedTabs = mutableStateMapOf<Pair<String, String>, String>()
    val macBrowserTabs = mutableStateMapOf<WorkspaceBrowserKey, Boolean>()
    val localTabs = mutableMapOf<Pair<String, String>, WorkspaceLocalTabs>()
    var preferredMac by mutableStateOf<String?>(null)
    val reads = WorkspaceReadState()

    private val pendingTabs = mutableMapOf<Pair<String, String>, String?>()
    private var writeTab: ((Pair<String, String>, String?) -> Unit)? = null

    /** The initial disk read may finish after a route or gesture has selected a tab.
     * Explicit changes, including a close, always take precedence over that read. */
    fun restoreTabs(
        saved: Map<Pair<String, String>, String>,
        write: (Pair<String, String>, String?) -> Unit,
    ) {
        if (demo || writeTab != null) return
        selectedTabs.putAll(if (pendingTabs.isEmpty()) saved else saved.filterKeys { it !in pendingTabs })
        writeTab = write
        pendingTabs.forEach { (key, tab) -> if (saved[key] != tab) write(key, tab) }
        pendingTabs.clear()
    }

    fun rememberTab(row: WsItem) {
        val key = row.macId to row.id
        val changed = selectedTabs[key] != row.active
        row.active?.let { selectedTabs[key] = it } ?: selectedTabs.remove(key)
        if (demo) return
        val write = writeTab
        if (write == null) pendingTabs[key] = row.active
        else if (changed) write(key, row.active)
    }

    fun forgetWorkspaces(closed: Collection<WsItem>) {
        if (closed.isEmpty()) return
        val keys = closed.mapTo(mutableSetOf()) { it.macId to it.id }
        for (row in closed) {
            reads.forget(row)
            rememberTab(row.copy(active = null))
            localTabs.remove(row.macId to row.id)
        }
        macBrowserTabs.keys.filter { (it.mac to it.workspace) in keys }.forEach { macBrowserTabs.remove(it) }
    }

    fun opening(row: WsItem): WsItem {
        val chosen = (if (row.waiting) row.tabs.firstOrNull { it.unread }?.id else null)
            ?: selectedTabs[row.macId to row.id]?.takeIf { id -> row.tabs.any { it.id == id } }
            ?: row.active
        return row.copy(active = chosen)
    }
}

private val LocalWorkspaceSource = compositionLocalOf<WorkspaceSource> { error("Missing workspace store") }

@Composable
internal fun workspaceSource() = LocalWorkspaceSource.current

@Composable
internal fun workspaceBadge(): Int {
    val source = workspaceSource()
    return remember(source.rows) { source.rows.count { it.waiting && !it.offline } }
}

@Composable
internal fun WorkspaceProvider(content: @Composable () -> Unit) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val prefs = LocalPrefs.current
    val teamId by live.teamId.collectAsState()
    var demoTeam by remember(prefs) { mutableStateOf(prefs.getString("activeTeam", null)) }
    DisposableEffect(prefs) {
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
            if (key == "activeTeam" || key == null) demoTeam = p.getString("activeTeam", null)
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val team = if (demo) demoTeam ?: "demo" else teamId.orEmpty()
    val source = remember(live, demo, team) { WorkspaceSource(team, demo) }
    if (demo) {
        val stress = developerStressRows()
        LaunchedEffect(stress, source) {
            if (stress != null) {
                if (source.savedDemo == null) source.savedDemo = source.rows
                source.rows = stress
            } else {
                source.savedDemo?.let { source.rows = it }
                source.savedDemo = null
            }
        }
    } else {
        val identity = LocalIdentity.current
        LaunchedEffect(source, identity, prefs) {
            if (team.isBlank()) return@LaunchedEffect
            val lease = prefs as? AccountPreferenceLease ?: return@LaunchedEffect
            try {
                val session = identity.cachedSession() ?: return@LaunchedEffect
                val account = session.text("id") ?: return@LaunchedEffect
                val sessionId = session.text("sessionId") ?: return@LaunchedEffect
                if (!lease.current || !matchesLiveLogin(session, lease.marker)) {
                    return@LaunchedEffect
                }
                val memory = WorkspaceTabMemory(identity.app, account, team) { lease.current }
                // A burst of paging needs only the latest choice in each workspace.
                // The queue lives on the UI dispatcher, while the store does IO.
                val changes = linkedMapOf<Pair<String, String>, String?>()
                val signal = Channel<Unit>(Channel.CONFLATED)
                val history = mutableListOf<WorkspaceHistoryChange>()
                suspend fun flushHistory() {
                    if (history.isEmpty() || !lease.current) return
                    val batch = history.toList()
                    history.clear()
                    withContext(NonCancellable) { memory.saveHistory(batch) }
                }
                try {
                    val restored = memory.history()
                    if (!lease.current) return@LaunchedEffect
                    source.history.restore(restored) { change ->
                        if (lease.current) {
                            history += change
                            signal.trySend(Unit)
                        }
                    }
                    val tabs = memory.load()
                    if (!lease.current) return@LaunchedEffect
                    source.restoreTabs(tabs) { key, value ->
                        if (lease.current) {
                            changes[key] = value
                            signal.trySend(Unit)
                        }
                    }
                    for (event in signal) {
                        if (!lease.current || identity.cachedSession()?.text("sessionId") != sessionId) break
                        flushHistory()
                        while (changes.isNotEmpty()) {
                            val key = changes.keys.first()
                            val value = changes.remove(key)
                            memory.set(key.first, key.second, value)
                        }
                    }
                } finally {
                    // Preserve the last tap on navigation only for this login.
                    if (history.isNotEmpty() && lease.current) withContext(NonCancellable) {
                        if (identity.cachedSession()?.text("sessionId") == sessionId) flushHistory()
                    }
                }
            } catch (_: IdentityError) {
                // Selection stays in memory if this device cannot read its account vault.
            }
        }
        val loading by live.loading.collectAsState()
        val error by live.error.collectAsState()
        val raw by live.workspaces.collectAsState()
        val sidebar by live.sidebar.collectAsState()
        val sidebarLayouts by live.sidebarLayouts.collectAsState()
        val personal by live.personal.collectAsState()
        val roster by live.macs.collectAsState()
        val preferredMac by live.macId.collectAsState()
        val status by live.status.collectAsState()
        val daemon = remember(live) { WorkspaceDaemon(live) }
        LaunchedEffect(source, raw, sidebar, sidebarLayouts, personal, roster, loading, error, preferredMac, status) {
            val macs = roster.filter { it.teamId == team }.map { WsMac(it.id, it.name, it.online, it.offlineReason, it.lastSeen) }
            source.preferredMac = preferredMac
            source.macs = macs
            source.failed = error != null
            val byId = macs.associateBy { it.id }
            val ids = byId.keys
            val fresh = withContext(Dispatchers.Default) {
                raw.filter { it.optString("macId") in ids }.mapNotNull(daemon::parse)
                    .distinctBy { it.macId to it.id }
                    .map { row ->
                        val mac = byId.getValue(row.macId)
                        val offline = !mac.online || status[row.macId] == LiveStatus.OFFLINE
                        row.copy(mac = mac.name, offline = offline, waiting = !offline && row.waiting)
                    }
            }
            if (fresh.isNotEmpty() || (!loading && error == null)) source.rows = fresh
            else source.rows = source.rows.filter { it.macId in ids }
            source.knownMacs = (source.knownMacs.intersect(ids) +
                ids.filter { status[it] == LiveStatus.CONNECTED })
            source.loading = loading
        }
    }
    CompositionLocalProvider(LocalWorkspaceSource provides source, content = content)
}
