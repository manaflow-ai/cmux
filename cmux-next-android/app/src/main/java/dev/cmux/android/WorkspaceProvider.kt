package dev.cmux.android

import androidx.compose.runtime.*
import kotlinx.coroutines.Dispatchers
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
    val selectedTabs = mutableStateMapOf<Pair<String, String>, String>()
    val macBrowserTabs = mutableStateMapOf<WorkspaceBrowserKey, Boolean>()
    val localTabs = mutableMapOf<Pair<String, String>, WorkspaceLocalTabs>()
    var preferredMac by mutableStateOf<String?>(null)

    fun rememberTab(row: WsItem) {
        val key = row.macId to row.id
        row.active?.let { selectedTabs[key] = it } ?: selectedTabs.remove(key)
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
        val loading by live.loading.collectAsState()
        val error by live.error.collectAsState()
        val raw by live.workspaces.collectAsState()
        val sidebar by live.sidebar.collectAsState()
        val personal by live.personal.collectAsState()
        val roster by live.macs.collectAsState()
        val preferredMac by live.macId.collectAsState()
        val status by live.status.collectAsState()
        val daemon = remember(live) { WorkspaceDaemon(live) }
        LaunchedEffect(source, raw, sidebar, personal, roster, loading, error, preferredMac, status) {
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
