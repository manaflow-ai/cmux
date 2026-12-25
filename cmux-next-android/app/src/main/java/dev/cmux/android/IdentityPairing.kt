package dev.cmux.android

import android.content.Context
import android.os.Build
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

internal interface IdentityChannel {
    suspend fun send(data: ByteArray)
    suspend fun receive(): ByteArray
    suspend fun close()
}

/** Reuse a link only while the person and all dial options still match. */
private data class DialSettings(
    val transport: String,
    val fallback: Boolean,
    val relayOnly: Boolean,
    val blockUdp: Boolean,
    val proxyOnly: Boolean,
    val dropWireguard: Boolean,
    val forceRelay: Boolean,
    val noVideoLane: Boolean,
    val ultra: String,
)

/** One authenticated Rust link per Mac across activity recreation. Only auth sees an unapproved link. */
private object PairedLinks {
    data class Entry(
        val sessionId: String, val settings: DialSettings, val link: MacLink,
        val mailbox: ChiefMailboxBinding?,
    )

    private val entries = mutableMapOf<String, Entry>()
    private val attempts = mutableMapOf<Job, String>()
    private var resetting = false
    private val locks = Array(16) { Mutex() }

    fun lock(id: String) = locks[id.hashCode() and 15]

    @Synchronized
    fun begin(job: Job, id: String) {
        if (resetting) throw IdentityError("Removing this phone from your Macs. Please try later.")
        attempts[job] = id
    }

    @Synchronized
    fun finish(job: Job) {
        attempts.remove(job)
    }

    @Synchronized
    fun active(id: String) = entries[id]?.takeUnless { it.link.isClosed }

    @Synchronized
    fun discard(id: String, stale: Entry): Boolean {
        if (entries[id] !== stale) return false
        entries.remove(id)
        return true
    }

    @Synchronized
    fun save(job: Job, id: String, entry: Entry) {
        job.ensureActive()
        entries[id] = entry
    }

    @Synchronized
    fun startReset(sessionId: String): Map<String, Entry> {
        if (resetting) throw IdentityError("Removal is in progress.")
        resetting = true
        attempts.keys.toList().forEach { it.cancel() }
        return entries.filterValues { it.sessionId == sessionId && !it.link.isClosed }
    }

    @Synchronized
    fun endReset() {
        resetting = false
    }

    @Synchronized
    fun drain(except: String? = null): List<MacLink> {
        attempts.filterValues { it != except }.keys.forEach { it.cancel() }
        val closing = entries.filterKeys { it != except }
        entries.keys.removeAll(closing.keys)
        return closing.values.map { it.link }
    }
}

internal suspend fun IdentityService.closeLinks(except: String? = null) {
    val links = PairedLinks.drain(except)
    withContext(NonCancellable) {
        links.forEach { runCatching { it.close() } }
    }
}

internal fun IdentityService.isPaired(macId: String) = PairedLinks.active(macId) != null

internal fun IdentityService.chiefMailboxBinding(macId: String) = PairedLinks.active(macId)?.mailbox

internal fun IdentityService.linkPath(macId: String): String? = PairedLinks.active(macId)?.link?.path

internal fun IdentityService.linkPeerScope(macId: String): String? = PairedLinks.active(macId)?.link?.peerScope

internal fun IdentityService.linkReport(macId: String) = PairedLinks.active(macId)?.link?.report()

/** One diagnostics reader per admitted Rust link. The active-account fence is PairedLinks. */
internal fun IdentityService.startLinkDiagnostics(
    macId: String,
    scope: kotlinx.coroutines.CoroutineScope,
    timelineOn: () -> Boolean,
    onSample: (LinkDiagnosticsSample) -> Unit,
    onRepair: (LinkRepairSample) -> Unit = {},
): LinkDiagnosticsSession? = PairedLinks.active(macId)?.link?.startDiagnostics(scope, timelineOn, onSample, onRepair)

/** A resume probes only an existing admitted link. An old timeout must
 * neither close a replacement nor cause a new pairing prompt. */
internal suspend fun IdentityService.probeLink(macId: String): Boolean {
    val observed = PairedLinks.active(macId) ?: return false
    val alive = try {
        withTimeoutOrNull(1_000L) { observed.link.ping() } != null
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        false
    }
    if (!alive && PairedLinks.discard(macId, observed)) {
        withContext(NonCancellable) { runCatching { observed.link.close() } }
    }
    return PairedLinks.active(macId)?.sessionId == observed.sessionId
}

internal fun IdentityService.isPairedSession(macId: String, sessionId: String) =
    PairedLinks.active(macId)?.sessionId == sessionId

internal suspend fun IdentityService.wasPaired(macId: String): Boolean = identityIO {
    val account = session()
    isPairedSession(macId, account.getString("sessionId")) ||
        IdentityProof(app, account.getString("id"), phoneId(account), macId).wasPaired()
}

internal suspend fun IdentityService.pair(macId: String, onWaiting: (Boolean) -> Unit = {}) {
    connect(macId, onWaiting)
}

/** Register before reading credentials, so sign-out cancels a queued prewarm
 * before resetting the shared signaling sockets. No approval request is made. */
internal suspend fun IdentityService.prepareLink(teamId: String, networkChanged: Boolean) = identityIO {
    require(Regex("[a-zA-Z0-9_-]{1,128}").matches(teamId))
    coroutineScope {
        val job = currentCoroutineContext()[Job]!!
        PairedLinks.begin(job, "")
        try {
            val account = session()
            val device = phoneId(account)
            if (!networkChanged) registerPhone(account, teamId, device)
            currentCoroutineContext().ensureActive()
            LinkTransport.setBuildSpace(IdentityHttp.buildSpace)
            LinkTransport.prepare(IdentityServer.MOBILE.base, account.getString("access"), teamId, device, networkChanged)
        } finally {
            PairedLinks.finish(job)
        }
    }
}

internal suspend fun IdentityService.connect(
    macId: String,
    onWaiting: (Boolean) -> Unit = {},
): MacLink = identityIO {
    PairedLinks.lock(macId).withLock {
        coroutineScope {
            val job = currentCoroutineContext()[Job]!!
            PairedLinks.begin(job, macId)
            try {
                connectOnce(macId, job, onWaiting)
            } finally {
                PairedLinks.finish(job)
            }
        }
    }
}

private suspend fun IdentityService.connectOnce(macId: String, job: Job, onWaiting: (Boolean) -> Unit): MacLink {
    val account = session()
    val sessionId = account.getString("sessionId")
    val settings = app.getSharedPreferences("cmux", Context.MODE_PRIVATE)
    val transport = when (settings.getString("transport", null)) {
        "webrtc" -> "webrtc"
        "tailscale" -> "tailnet"
        else -> "wireguard"
    }
    val options = DialSettings(
        transport, transport == "tailnet" && settings.getBoolean("tailscaleFallback", false),
        DeveloperBackend.relayOnly || settings.getBoolean("relayOnly", false), settings.getBoolean("blockUDP", false),
        settings.getBoolean("proxyOnly", false), settings.getBoolean("dropWireGuard", false),
        settings.getBoolean("forceRelay", false), settings.getBoolean("browserVideoOnChannel", false),
        settings.getString("ultra", null)?.takeIf { it in setOf("always", "off") } ?: "auto",
    )
    PairedLinks.active(macId)?.let {
        if (it.sessionId == sessionId && it.settings == options) return it.link
        it.link.close()
    }

    val mac = macs().firstOrNull { it.id == macId } ?: throw IdentityError("Choose a Mac on this account.")
    if (!mac.online) throw IdentityError("Your Mac is offline. Open cmux on the Mac and try again.", IdentityIssue.OFFLINE)
    val phone = phoneId(account)
    registerPhone(account, mac.teamId, phone)

    val active = session()
    if (active.getString("sessionId") != sessionId) throw IdentityError("Sign in again.", IdentityIssue.SIGNED_OUT)
    LinkTransport.setBuildSpace(IdentityHttp.buildSpace)
    suspend fun dial(kind: String, token: String) = withTimeoutOrNull(60_000) {
        IdentityPresence.dialing()
        LinkTransport.connect(
            IdentityServer.MOBILE.base, token, mac.teamId, phone, mac.id, kind,
            relayOnly = options.relayOnly, blockUdp = options.blockUdp,
            proxyOnly = options.proxyOnly, dropWireguard = options.dropWireguard,
            forceRelay = options.forceRelay, noVideoLane = options.noVideoLane, ultra = options.ultra,
        )
    } ?: throw IdentityError("The Mac took too long to connect. Try again.")
    // Tailscale only means exactly that unless the user opted into a fallback.
    // A failed challenge or refused pairing must never trigger another attempt.
    suspend fun connectWith(token: String): MacLink = try {
        dial(transport, token)
    } catch (failure: LinkFailure) {
        if (!failure.allowsFallback(options.fallback)) throw failure
        dial("wireguard", token)
    }
    val link = try {
        connectWith(active.getString("access"))
    } catch (failure: LinkFailure) {
        if (!failure.unauthorized) throw failure
        val fresh = refreshed(active)
        try {
            connectWith(fresh.getString("access"))
        } catch (retry: LinkFailure) {
            if (!retry.unauthorized) throw retry
            refusedFreshToken(fresh)
        }
    }
    var admitted = false
    try {
        val keys = IdentityProof(app, account.getString("id"), phone, mac.id)
        keys.authenticate(onWaiting) { args -> link.authChannel(args) }
        // Capture public key identities only while the link is authenticated. A missing
        // box or unavailable hardware must never prevent use of the ordinary link.
        val mailbox = try { keys.chiefMailboxBinding(sessionId) } catch (_: Exception) { null }
        PairedLinks.save(job, macId, PairedLinks.Entry(sessionId, options, link, mailbox))
        admitted = true
        return link
    } finally {
        if (!admitted) withContext(NonCancellable) { runCatching { link.close() } }
    }
}

internal suspend fun IdentityService.registerPhone(
    account: JSONObject, teamId: String, deviceId: String, presence: Boolean = false,
) {
    requireCurrentLogin(account)
    val name = Build.MODEL.take(64).ifBlank { "Android" } + if (presence) " (presence)" else ""
    val device = JSONObject().put("deviceId", deviceId).put("kind", "phone").put("teamId", teamId).put("name", name)
    val registered = request(
        account, IdentityServer.MOBILE, "/v1/devices", "POST", device, timeout = if (presence) 5_000 else 30_000,
    ).value("Couldn’t register this phone.").getJSONObject("device")
    requireCurrentLogin(account)
    if (registered.text("deviceId") != deviceId || registered.text("teamId") != teamId ||
        registered.text("ownerUserId") != account.getString("id") || registered.text("kind") != "phone"
    ) throw IdentityError("Couldn’t verify this phone’s registration.")
}

private suspend fun MacLink.authChannel(args: Map<String, String>): IdentityChannel {
    val channel = openChannel("auth", JSONObject(args).toString())
    return object : IdentityChannel {
        override suspend fun send(data: ByteArray) = channel.send(data)
        override suspend fun receive() = channel.recv() ?: throw IdentityError("The Mac closed pairing.")
        override suspend fun close() = channel.close()
    }
}

internal suspend fun IdentityService.removeThisPhoneFromMacs() = identityIO {
    val account = session()
    val id = account.getString("id")
    val phone = phoneId(account)
    val active = PairedLinks.startReset(account.getString("sessionId"))
    try {
        for ((macId, entry) in active) {
            runCatching { IdentityProof(app, id, phone, macId).unpair { entry.link.authChannel(it) } }
        }
    } finally {
        try {
            withContext(NonCancellable) {
                closeLinks()
                IdentityProof(app, id, phone, "").resetKeys()
                clearAllBrowserSignIns(app)
                Unit
            }
        } finally {
            PairedLinks.endReset()
        }
    }
}

/** Exact link identity fence for long-lived acpmux hubs. */
internal fun IdentityService.linkIsCurrent(macId: String, expected: MacLink): Boolean =
    PairedLinks.active(macId)?.link === expected
