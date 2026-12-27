package dev.cmux.android

import android.content.SharedPreferences
import android.os.Build
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.retryDelayMs

internal val LocalLive = staticCompositionLocalOf<LiveSession> { error("Missing live session") }

@Composable
internal fun LiveProvider(
    runSession: suspend (LiveSession) -> Unit = { it.run() },
    content: @Composable () -> Unit,
) {
    val identity = LocalIdentity.current
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val session = remember(identity, prefs, demo) { LiveSession(identity, prefs, demo) }
    val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
    if (!demo) {
        TelemetrySession(session, lifecycle)
        DisposableEffect(session) {
            onDispose { session.dispose() }
        }
        val background = rememberFeedNotificationConnection(session)
        LaunchedEffect(session, background) {
            snapshotFlow { background.value }.collect { enabled ->
                if (!enabled && !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                    session.foreground(false)
                }
            }
        }
        DisposableEffect(session, lifecycle) {
            val observer = LifecycleEventObserver { _, event ->
                when (event) {
                    Lifecycle.Event.ON_START -> session.foreground(true)
                    Lifecycle.Event.ON_STOP -> session.foreground(false, background.value)
                    else -> Unit
                }
            }
            val settings = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
                if (key == "transport") session.refresh()
                if (key == "matchMacTheme" || key == null) {
                    val enabled = prefs.getBoolean("matchMacTheme", true)
                    session.macAppearance.matchesMac = enabled
                    if (enabled) session.appearanceFeed.focus(session.appearanceFeed.focusedMacId)
                }
            }
            prefs.registerOnSharedPreferenceChangeListener(settings)
            lifecycle.addObserver(observer)
            onDispose {
                session.foreground(false)
                lifecycle.removeObserver(observer)
                prefs.unregisterOnSharedPreferenceChangeListener(settings)
            }
        }
        LaunchedEffect(session) { runSession(session) }
    }
    CompositionLocalProvider(
        LocalLive provides session,
        LocalMacAppearance provides session.macAppearance,
        content = content,
    )
}

internal enum class LiveStatus { OFFLINE, CONNECTING, CONNECTED, FAILED }

/** Keep the user's target even if it becomes unavailable. Never redirect an action to a
 * different online Mac because the intended one went away. */
internal fun chooseLiveMac(roster: List<IdentityMac>, approved: Set<String>, preferred: String?): String? {
    val owned = roster.filter { it.id in approved }
    return owned.firstOrNull { it.id == preferred }?.id
        ?: owned.firstOrNull { it.online }?.id
        ?: owned.firstOrNull()?.id
}

internal fun liveRosterChanged(before: List<IdentityMac>, after: List<IdentityMac>): Boolean {
    fun key(list: List<IdentityMac>) = list.associate { it.id to it.copy(lastSeen = null) }
    return key(before) != key(after)
}

/** Presence snapshots replace only the active team's devices. A delta can change a
 * single Mac, but never move a device between accounts or teams. */
internal fun liveRosterAfter(
    before: List<IdentityMac>, team: String, update: IdentityPresenceUpdate,
): List<IdentityMac> {
    val foreign = before.filterNot { it.teamId == team }.mapTo(mutableSetOf()) { it.id }
    if (update.macs.any { it.teamId != team || it.id in foreign }) return before
    val members = linkedMapOf<String, IdentityMac>()
    if (!update.snapshot) before.filter { it.teamId == team }.associateByTo(members) { it.id }
    update.removedId?.let { members.remove(it) }
    update.macs.associateByTo(members) { it.id }
    val next = before.filterNot { it.teamId == team } + members.values
    return if (liveRosterChanged(before, next)) next else before
}

/** Account-scoped orchestration only. Pairing verifies the Mac before any service opens.
 * Dial, lanes, transport policy and the reconnection schedule use the mobile Rust link. */
internal class LiveSession(
    private val identity: IdentityService,
    private val prefs: SharedPreferences,
    private val demo: Boolean,
) {
    private val questionDrafts = AgentQuestionDraftStore(prefs)
    private val appearanceCache = macAppearanceCache(identity, prefs, demo)
    val macAppearance = MacAppearanceThemeStore(
        appearanceCache,
        matchesMac = !demo && prefs.getBoolean("matchMacTheme", true),
        onMatchesMacChanged = { value -> prefs.edit().putBoolean("matchMacTheme", value).apply() },
    )
    val terminalThemes = TerminalHostThemes(appearanceCache.load())
    val appearanceFeed = MacAppearanceFeed(macAppearance, terminalThemes::apply)

    internal fun draftOwner(mac: String, session: String?): String? {
        val team = activeTeam.value ?: return null
        return if (ownsFeedMac(team, mac)) questionOwner(team, mac, session) else null
    }

    internal fun discardQuestion(row: AgentRow, owner: String?) = questionDrafts.clear(row, owner)

    val telemetry = TelemetryRecorder()
    private val roster = MutableStateFlow<List<IdentityTeam>>(emptyList())
    private val devices = MutableStateFlow<List<IdentityMac>>(emptyList())
    private val activeTeam = MutableStateFlow<String?>(null)
    private val activeMac = MutableStateFlow<String?>(null)
    private val pending = MutableStateFlow(!demo)
    private val failure = MutableStateFlow<String?>(null)
    private val connections = MutableStateFlow<Map<String, LiveStatus>>(emptyMap())
    private val startup = MutableStateFlow<Map<String, String>>(emptyMap())
    private val rows = MutableStateFlow<List<JSONObject>>(emptyList())
    private val documents = MutableStateFlow<Map<String, JSONObject>>(emptyMap())
    private val layouts = MutableStateFlow<Map<String, JSONObject>>(emptyMap())
    private val arrangements = MutableStateFlow<Map<String, JSONObject>>(emptyMap())
    private val reports = MutableSharedFlow<JSONObject>(
        extraBufferCapacity = 128, onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    private val posts = MutableSharedFlow<JSONObject>(
        extraBufferCapacity = 128, onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )

    val teams = roster.asStateFlow()
    val macs = devices.asStateFlow()
    val teamId = activeTeam.asStateFlow()
    val macId = activeMac.asStateFlow()
    val loading = pending.asStateFlow()
    val error = failure.asStateFlow()
    val status = connections.asStateFlow()
    val starting = startup.asStateFlow()
    val workspaces = rows.asStateFlow()
    val sidebar = documents.asStateFlow()
    val sidebarLayouts = layouts.asStateFlow()
    val personal = arrangements.asStateFlow()
    val agentChanges = reports.asSharedFlow()
    val notifications = posts.asSharedFlow()
    val macRequests = MacNeedsYouFeed()

    private val visible = MutableStateFlow(false)
    private val activity = MutableStateFlow(LiveActivity.STOPPED)
    private val retained = MutableStateFlow<String?>(null)
    private val refreshes = MutableStateFlow(0L)
    private val lists = java.util.concurrent.ConcurrentHashMap<String, LiveEvents>()
    private val openChannels = java.util.WeakHashMap<MacChannel, String?>()
    // One acpmux split hub per authenticated Mac. It outlives individual AgentRpc views.
    private val agentHubs = mutableMapOf<String, AgentHub>()
    private val agentHubLock = Mutex()
    private val switching = Mutex()
    @Volatile private var ownerGeneration = 0L
    @Volatile private var approved = emptySet<String>()

    fun dispose() {
        appearanceFeed.close()
        terminalThemes.clear()
    }

    /** Retain only an existing subscription for an opted-in foreground service. A stopped
     * activity cannot open more channels, make an RPC or dial a replacement connection. */
    fun foreground(value: Boolean, retainNotifications: Boolean = false) {
        if (demo) return
        val leaving = visible.value && !value
        val resuming = retained.value != null && value
        val keep = activeMac.value?.takeIf {
            !value && retainNotifications && connections.value[it] == LiveStatus.CONNECTED
        }
        retained.value = keep
        visible.value = value
        activity.value = when {
            value || keep != null -> LiveActivity.ACTIVE
            leaving -> LiveActivity.AWAY
            else -> LiveActivity.STOPPED
        }
        if (resuming) refresh()
    }

    fun refresh() {
        if (visible.value) refreshes.update { it + 1 }
    }

    suspend fun pullWorkspaces() {
        if (!visible.value) return
        val subscribers = approved.mapNotNull { lists[it] }
        if (subscribers.isEmpty() && !pending.value) refresh()
        else pullWorkspaceMacs(subscribers)
    }

    fun relistWorkspaces(macId: String? = null) {
        if (!visible.value) return
        for (id in approved) {
            if (macId == null || id == macId) lists[id]?.request(joining = false)
        }
    }

    suspend fun selectTeam(id: String) {
        if (demo) return
        switching.withLock {
            if (id == activeTeam.value) return
            closeAgentHubs()
            identity.selectTeam(id)
            resetTeam(id)
            refresh()
        }
    }

    private suspend fun resetTeam(id: String) {
        approved = emptySet()
        macRequests.retain(emptySet())
        appearanceFeed.retain(emptySet())
        appearanceFeed.focus(null)
        terminalThemes.clear()
        macAppearance.forgetCurrent()
        closeAgentHubs()
        activeMac.value = null
        rows.value = emptyList()
        documents.value = emptyMap()
        layouts.value = emptyMap()
        arrangements.value = emptyMap()
        connections.value = emptyMap()
        startup.value = emptyMap()
        activeTeam.value = id
    }

    fun selectMac(id: String) {
        val team = activeTeam.value ?: return
        if (id !in approved || devices.value.none { it.teamId == team && it.id == id }) return
        activeMac.value = id
        prefs.edit().putString("live.mac.$team", id).apply()
    }

    internal fun folderMode(macId: String): String = settingsFolderMode(
        macId, prefs.getString("folderAccess.$macId", null), prefs.getBoolean("folderAllowAll", false),
    )

    internal fun folderAllowedUpFront(macId: String): Boolean =
        !prefs.contains("folderAccess.$macId") && prefs.getBoolean("folderAllowAll", false)

    /** An active-team, approved link may be reconnecting. A stale menu
     * cannot confer authority on a new team or login. */
    internal fun ownsFeedMac(team: String, mac: String): Boolean =
        !demo && team.isNotBlank() && team == activeTeam.value &&
            (prefs as? AccountPreferenceLease)?.current == true && !identity.sessionExpired.value &&
            mac in approved && devices.value.any { it.id == mac && it.teamId == team }

    internal fun linkedForFeed(team: String, mac: String): Boolean = activeApprovedMac(team, mac)

    private fun activeApprovedMac(team: String, mac: String): Boolean =
        visible.value && ownsFeedMac(team, mac) && devices.value.any { it.id == mac && it.online }

    private fun target(requested: String?): String {
        val mac = requested ?: activeMac.value ?: throw LiveError("offline")
        if (!visible.value || demo) throw LiveError("closed")
        if (LinkTransport.network.value == null) throw LiveError("offline")
        if (mac !in approved) throw LiveError("unpaired")
        if (devices.value.none { it.id == mac && it.online && it.teamId == activeTeam.value }) {
            throw LiveError("offline")
        }
        return mac
    }

    suspend fun link(macId: String? = null): MacLink {
        val id = target(macId)
        val link = identity.connect(id)
        target(id)
        if (link.isClosed) throw LiveError("closed")
        return link
    }

    /** Return the authenticated Mac's shared acpmux hub, creating it once per link. */
    internal suspend fun agentHub(macId: String): AgentHub {
        val id = target(macId)
        val team = activeTeam.value ?: throw LiveError("offline")
        val generation = ownerGeneration
        agentHubLock.withLock {
            agentHubs[id]?.takeIf { it.isCurrent() }?.let { return it }
        }
        // Dial outside the cache mutex. A replacement team or login invalidates
        // the generation while we wait and also before the first wire operation.
        val observed = link(id)
        fun current() = generation == ownerGeneration && activeApprovedMac(team, id) &&
            LinkTransport.network.value != null && identity.linkIsCurrent(id, observed)
        if (!current()) throw LiveError("closed")
        val split = observed.openAcpmuxSplit()
        val candidate = AgentHub(split, ::current)
        var previous: AgentHub? = null
        var admitted = false
        try {
            return agentHubLock.withLock {
                if (!candidate.isCurrent()) throw LiveError("closed")
                agentHubs[id]?.takeIf { it.isCurrent() }?.let { return@withLock it }
                previous = agentHubs.put(id, candidate)
                admitted = true
                candidate
            }
        } finally {
            if (!admitted) candidate.close()
            previous?.close()
        }
    }

    private suspend fun closeAgentHubs() = withContext(NonCancellable) {
        val closing = agentHubLock.withLock {
            ownerGeneration++
            agentHubs.values.toList().also { agentHubs.clear() }
        }
        closing.forEach { it.close() }
    }

    /** Starts the one observer/diagnostic reader for this admitted link generation. */
    internal fun startLinkDiagnostics(
        macId: String,
        scope: kotlinx.coroutines.CoroutineScope,
        timelineOn: () -> Boolean,
        onSample: (LinkDiagnosticsSample) -> Unit,
        onRepair: (LinkRepairSample) -> Unit = {},
    ): LinkDiagnosticsSession? = identity.startLinkDiagnostics(macId, scope, timelineOn, onSample, onRepair)

    suspend fun channel(
        service: String,
        args: JSONObject = JSONObject(),
        lane: String = "bulk",
        macId: String? = null,
    ): MacChannel {
        val id = target(macId)
        val opened = link(id).openChannel(service, args.toString(), lane)
        try {
            currentCoroutineContext().ensureActive()
            synchronized(openChannels) {
                target(id)
                openChannels[opened] = id.takeIf { service == "daemon" && lane == "list" }
            }
            return opened
        } catch (failure: Exception) {
            release(opened)
            throw failure
        }
    }

    suspend fun request(method: String, params: JSONObject = JSONObject(), macId: String? = null): JSONObject =
        withDaemon(target(macId)) { it.request(method, params) }

    suspend fun resource(
        operation: String, params: JSONObject = JSONObject(), macId: String? = null, idempotencyKey: String? = null,
    ): JSONObject = withDaemon(target(macId)) { it.resource(operation, params, idempotencyKey) }

    /** A group of dependent operations must never resume on another daemon after a reconnect. */
    suspend fun <T> withDaemon(macId: String, block: suspend (LiveDaemon) -> T): T =
        daemonSession(macId, {}, block = block)

    private suspend fun release(channel: MacChannel) = withContext(NonCancellable) {
        runCatching { channel.close() }
        Unit
    }

    private suspend fun <T> daemonSession(
        id: String, event: (JSONObject) -> Unit, lane: String = "bulk", block: suspend (LiveDaemon) -> T,
    ): T = withContext(Dispatchers.IO) {
        val channel = channel("daemon", lane = lane, macId = id)
        val daemon = LiveDaemon(LiveLines(channel))
        val reader = launch { daemon.listen(event) }
        val requests = if (lane == "list") launch { macRequests.read(this@LiveSession, id) } else null
        val appearance = if (lane == "list") launch {
            var unsupported = false
            followLiveChannel(
                allowed = { !unsupported && visible.value && id in approved && devices.value.any { it.id == id && it.online } },
                onUnavailable = { if (it is LinkFailure && it.unknownService) unsupported = true },
            ) { ready ->
                // Other channels still own this transport when appearance closes.
                appearanceFeed.read(this@LiveSession, id, ready)
            }
        } else null
        try {
            val info = LiveRpc.info(
                identity.deviceId(), Build.MODEL.take(64).ifBlank { "Android" },
                WorkspaceListCapabilities.forSettings(
                    prefs.getString("devswitch.workspaces.omitEmpty", "auto"),
                    prefs.getString("devswitch.workspaces.slim", "auto"),
                ),
            )
            daemon.request("set-client-info", info)
            block(daemon)
        } finally {
            appearance?.cancel()
            requests?.cancel()
            reader.cancel()
            release(channel)
        }
    }

    /** Lifecycle cancellation ends each subscriber before its link is disposed. */
    suspend fun run() = withContext(Dispatchers.IO) {
        if (demo) return@withContext
        launch {
            visible.filter { !it }.collect {
                val keep = retained.value
                val closing = synchronized(openChannels) {
                    openChannels.filterValues { keep == null || it != keep }.keys.toList()
                }
                closing.forEach { release(it) }
                // Retention is only for the daemon notification subscription.
                closeAgentHubs()
            }
        }
        launch {
            retained.filterNotNull().collect { keep ->
                if (retained.value == keep) {
                    identity.closeLinks(except = keep)
                    connections.update { current ->
                        current.mapValues { (id, value) -> if (id == keep) value else LiveStatus.OFFLINE }
                    }
                }
            }
        }
        launch {
            // The Rust transport owns roaming and any pooled signaling connections. Preserve
            // links on a direct Wi-Fi/cellular handoff, then re-read presence and subscriptions.
            var previous: android.net.Network? = null
            combine(visible, activeTeam, LinkTransport.network) { foreground, team, network ->
                if (foreground && team != null && network != null) team to network else null
            }.collectLatest { target ->
                if (target == null) return@collectLatest
                val (team, network) = target
                val changed = previous != null && network != previous
                previous = network
                try {
                    identity.prepareLink(team, networkChanged = changed)
                } catch (_: Exception) {
                    // A failed warmup must not prevent a normal dial.
                    currentCoroutineContext().ensureActive()
                }
                if (changed) refresh()
            }
        }
        followLiveLifecycle(
            activity = combine(activity, LinkTransport.network) { phase, network ->
                if (network != null) phase else {
                    if (phase == LiveActivity.ACTIVE) {
                        pending.value = false
                        failure.value = "You’re offline. Check your connection and try again."
                        if (retained.value != null) foreground(false)
                    }
                    LiveActivity.STOPPED
                }
            },
            probe = {
                coroutineScope {
                    approved.forEach { mac ->
                        launch {
                            if (!identity.probeLink(mac)) {
                                connections.update { it + (mac to LiveStatus.OFFLINE) }
                            }
                        }
                    }
                }
            },
            disconnect = {
                connections.update { current -> current.mapValues { LiveStatus.OFFLINE } }
                startup.value = emptyMap()
                closeAgentHubs()
                identity.closeLinks()
            },
        ) {
            refreshes.collectLatest {
                var failures = 0u
                while (currentCoroutineContext().isActive && visible.value) {
                    try {
                        synchronize()
                        break
                    } catch (e: Exception) {
                        currentCoroutineContext().ensureActive()
                        pending.value = false
                        failure.value = (e as? IdentityError)?.message ?: "Couldn’t refresh your Macs."
                        delay(retryDelayMs(++failures).toLong())
                    }
                }
            }
        }
    }

    private suspend fun synchronize() = coroutineScope {
        pending.value = true
        failure.value = null
        val round = refreshes.value
        val subscribers = mutableMapOf<String, Job>()
        val (team, online) = switching.withLock {
            val roster = identity.teams()
            val team = roster.firstOrNull { it.selected } ?: throw IdentityError("Choose a team.")
            val all = identity.bootstrapMacs(team.id)
            if (activeTeam.value != team.id) resetTeam(team.id)
            this@LiveSession.roster.value = roster
            team.id to replaceDevices(team.id, all, emptySet())
        }
        online.forEach { id -> subscribers[id] = launch { follow(id, round) } }

        // Preserve healthy daemon subscriptions when a different Mac wakes up. On an
        // overflow start from a new roster rather than guessing which changes were lost.
        val updates = Channel<IdentityPresenceUpdate>(64)
        launch {
            combine(visible, activeTeam, LinkTransport.network) { foreground, selected, network ->
                network.takeIf { foreground && selected == team }
            }.distinctUntilChanged().collectLatest { network ->
                if (network != null) identity.followPresence(team) { change ->
                    if (updates.trySend(change).isFailure && round == refreshes.value) refresh()
                }
            }
        }
        for (update in updates) {
            if (!visible.value || activeTeam.value != team || round != refreshes.value) continue
            switching.withLock {
                if (!visible.value || activeTeam.value != team || round != refreshes.value) return@withLock
                val previous = devices.value
                val latest = liveRosterAfter(previous, team, update)
                if (latest === previous) return@withLock
                val targets = replaceDevices(team, latest, subscribers.keys)
                for (id in subscribers.keys - targets) subscribers.remove(id)?.cancelAndJoin()
                for (id in targets - subscribers.keys) subscribers[id] = launch { follow(id, round) }
            }
        }
    }

    private suspend fun replaceDevices(
        team: String, all: List<IdentityMac>, following: Set<String>,
    ): Set<String> {
        val members = all.filter { it.teamId == team }
        val known = members.filter { identity.wasPaired(it.id) }.map { it.id }.toSet()
        val targets = members.filter { it.online && it.id in known }.map { it.id }.toSet()
        devices.value = all
        approved = known
        macRequests.retain(known)
        appearanceFeed.retain(known)
        val choice = activeMac.value ?: prefs.getString("live.mac.$team", null)
        activeMac.value = chooseLiveMac(members, known, choice)
        appearanceFeed.focus(activeMac.value)
        rows.update { list -> list.filter { it.text("macId")?.let(known::contains) == true } }
        documents.update { items -> items.filterKeys { it in known } }
        layouts.update { items -> items.filterKeys { it in known } }
        arrangements.update { items -> items.filterKeys { it in known } }
        startup.update { current -> current.filterKeys { it in following && it in targets } }
        connections.update { previous ->
            members.associate { member ->
                val id = member.id
                id to when {
                    id !in targets -> LiveStatus.OFFLINE
                    id in following -> previous[id] ?: LiveStatus.CONNECTING
                    else -> LiveStatus.CONNECTING
                }
            }
        }
        publishAvailability()
        return targets
    }

    private fun publishState(mac: String, state: LiveStatus) {
        startup.update { it - mac }
        connections.update { it + (mac to state) }
        publishAvailability()
    }

    private fun publishAvailability() {
        val current = connections.value.values
        pending.value = LiveStatus.CONNECTING in current && LiveStatus.CONNECTED !in current
        failure.value = if (LiveStatus.FAILED in current && LiveStatus.CONNECTED !in current)
            "Couldn’t load workspaces. Check the connection to your Mac and try again." else null
    }

    private suspend fun follow(mac: String, round: Long) {
        var held: LiveTree? = null
        fun current() = round == refreshes.value && mac in approved &&
            devices.value.any { it.id == mac && it.online && it.teamId == activeTeam.value }
        followLiveChannel(
            allowed = { current() && visible.value },
            onUnavailable = {
                if (current()) {
                    if (visible.value) publishState(mac, LiveStatus.FAILED)
                    else if (retained.value == mac) foreground(false)
                }
            },
        ) { ready ->
            val events = LiveEvents()
            lists[mac] = events
            try {
                publishState(mac, LiveStatus.CONNECTING)
                daemonSession(mac, lane = "list", event = { line ->
                    if (current() && (visible.value || retained.value == mac)) {
                        when (line.text("event")) {
                            "overflow" -> throw LiveError("overflow")
                            "mac-starting" -> if (connections.value[mac] == LiveStatus.CONNECTING) {
                                val step = if (line.text("state") == "restoring") "restoring" else "starting"
                                startup.update { it + (mac to step) }
                            }
                            "notification" -> posts.tryEmit(line.put("macId", mac))
                            "agent-changed" -> if (visible.value) reports.tryEmit(line.put("macId", mac))
                        }
                        if (visible.value) events.add(line)
                    }
                }) { daemon ->
                    val capabilities = daemon.request("identify").optJSONArray("capabilities")
                    val features = buildSet<String> {
                        if (capabilities != null) {
                            for (i in 0 until capabilities.length()) add(capabilities.optString(i))
                        }
                    }
                    daemon.request("subscribe", JSONObject().put("tree_events", "deltas"))
                    val tree = held?.takeIf { it.capabilities == features }
                        ?: LiveTree(mac, features).also { held = it }
                    val agents = LiveAgents()
                    var raw = emptyList<JSONObject>()
                    val arrangement = LiveArrangement(
                        features,
                        sidebar = { doc ->
                            if (current()) documents.update { current ->
                                if (doc == null) current - mac else current + (mac to doc)
                            }
                        },
                        layout = { layout ->
                            if (current()) layouts.update { current ->
                                if (layout == null) current - mac else current + (mac to layout)
                            }
                        },
                        personal = { data -> if (current()) arrangements.update { it + (mac to data) } },
                    )
                    try {
                        while (currentCoroutineContext().isActive && current()) {
                            if (!visible.value) awaitCancellation()
                            val batch = events.drain()
                            if (batch.reread) {
                                try { agents.reset(daemon.request("list-agents")) }
                                catch (_: LiveError) { agents.reset(JSONObject()) }
                            }
                            val changes = batch.changes.filter { it.text("event") == "agent-changed" }
                            if (!batch.reread) changes.forEach(agents::update)
                            if (batch.tree) raw = tree.refresh { fields -> daemon.request("list-workspaces", fields) }
                            currentCoroutineContext().ensureActive()
                            if (!current()) break
                            if (!visible.value) awaitCancellation()
                            arrangement.update(batch, daemon)
                            if (!current()) break
                            if (!visible.value) awaitCancellation()
                            if (batch.tree || changes.isNotEmpty()) {
                                val updated = agents.decorate(raw)
                                rows.update { all -> replaceLiveWorkspaceRows(devices.value, all, mac, updated) }
                            }
                            publishState(mac, LiveStatus.CONNECTED)
                            ready()
                            events.finish(batch)
                            events.await()
                        }
                    } finally {
                        arrangement.close()
                    }
                }
            } finally {
                lists.remove(mac, events)
                events.close()
            }
        }
    }
}
